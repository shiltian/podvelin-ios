import SwiftData
import SwiftUI

struct PlaylistScreen: View {
  @Environment(\.horizontalSizeClass) private var sizeClass
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let playlist: Playlist
  @State private var rename = false
  @State private var confirmDeletion = false

  var body: some View {
    Group {
      // Once its deletion is saved, a record no longer says it's deleted.
      if playlist.isDeleted || playlist.modelContext == nil {
        ContentUnavailableView("Playlist Unavailable", systemImage: "music.note.list")
      } else {
        details
          .sheet(isPresented: $rename) {
            PlaylistNameSheet(
              title: "Rename Playlist", confirmation: "Save", initialName: playlist.name
            ) {
              try model.library.renamePlaylist(playlist, to: $0)
            }
          }
          .confirmationDialog(
            "Delete \(playlist.name)?",
            isPresented: $confirmDeletion,
            titleVisibility: .visible
          ) {
            if model.playback.context == .playlist(playlist.id) {
              Button("Delete and Keep Listening", role: .destructive) {
                delete(continueEpisode: true)
              }
            }
            Button("Delete Playlist", role: .destructive) { delete(continueEpisode: false) }
            Button("Cancel", role: .cancel) {}
          }
      }
    }
    .background(PodvelinStyle.background.ignoresSafeArea())
  }

  private var details: some View {
    let items = model.library.items(in: playlist, order: playlist.displayOrder)
    let context = PlaybackContextID.playlist(playlist.id)

    return List {
      if items.isEmpty && !model.playback.resumes(context) {
        ContentUnavailableView(
          "No Episodes", systemImage: "text.badge.plus",
          description: Text("Use Add to Playlist from an episode’s menu.")
        )
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
      } else {
        PlaylistPlaceRow(playlist: playlist)
          .listRowBackground(Color.clear)
          .listRowSeparator(.hidden)

        Section("Episodes") {
          ForEach(items) { item in
            if let episode = item.episode {
              EpisodeCell(
                episode: episode,
                target: .occurrence(
                  episode, PlaybackOccurrence(context: context, entryID: item.id.uuidString)))
            }
          }
          .onDelete { offsets in
            let removed = offsets.map { items[$0] }
            edit { try model.library.removeItems(removed, from: playlist) }
          }
          .onMove { offsets, destination in
            edit {
              try model.library.moveItems(in: playlist, fromOffsets: offsets, toOffset: destination)
            }
          }
          .moveDisabled(playlist.displayOrder != .manual)
        }
      }
    }
    .podcastList()
    .navigationBarTitleDisplayMode(sizeClass == .regular ? .inline : .automatic)
    .navigationTitle(playlist.name)
    .toolbar {
      if playlist.displayOrder == .manual && !items.isEmpty {
        ToolbarItem(placement: .topBarTrailing) {
          EditButton()
        }
      }
      ToolbarItem(placement: .topBarTrailing) {
        options
      }
    }
  }

  private var options: some View {
    Menu {
      OrderMenus(
        orders: EpisodeOrders(display: playlist.displayOrder, playback: playlist.playbackOrder),
        allowsManual: true
      ) { field, order in
        edit { try model.library.setOrder(order, field: field, for: playlist) }
      }
      Button("Rename Playlist", systemImage: "pencil") { rename = true }
      Button("Delete Playlist", systemImage: "trash", role: .destructive) {
        confirmDeletion = true
      }
    } label: {
      Label("Playlist Options", systemImage: "ellipsis.circle")
    }
  }

  private func edit(_ change: () throws -> Void) {
    model.perform { try model.editPlaylist(playlist, change) }
  }

  private func delete(continueEpisode: Bool) {
    if model.deletePlaylist(playlist, continueEpisode: continueEpisode) { dismiss() }
  }
}

/// Where the playlist is and its Resume or Play button. It follows the player on its own,
/// so the page around it isn't redrawn as the playing time moves.
private struct PlaylistPlaceRow: View {
  @Environment(PodvelinModel.self) private var model
  let playlist: Playlist

  var body: some View {
    let place = PlaybackTarget.place(.playlist(playlist.id))
    let point = model.playback.resumePoint(for: .playlist(playlist.id))
    VStack(alignment: .leading, spacing: 10) {
      if let point {
        Text(point.entry.episode.title).font(.headline)
        Text("At \(PodvelinStyle.time(point.position))")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      Button {
        model.playOrPause(place)
      } label: {
        PlaybackActionLabel(
          state: model.playback.controlState(for: place),
          idleTitle: model.playback.resumes(.playlist(playlist.id)) ? "Resume" : "Play Playlist",
          spinnerTint: PodvelinStyle.onAccent
        )
        .foregroundStyle(PodvelinStyle.onAccent)
      }
      .buttonStyle(.borderedProminent)
      Text("Playback order: \(playlist.playbackOrder.title)")
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
    .padding(.vertical, 8)
  }
}

struct PlaylistPicker: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @Query(LibraryQuery.playlists) private var playlists: [Playlist]
  @State private var create = false
  @State private var error: String?
  let episode: Episode

  var body: some View {
    NavigationStack {
      List {
        if let error {
          InlineIssue(title: "Couldn’t Add Episode", detail: error)
        }
        Section {
          ForEach(playlists) { playlist in
            Button {
              do {
                try model.editPlaylist(playlist) { try model.library.add(episode, to: playlist) }
                dismiss()
              } catch {
                self.error = error.localizedDescription
              }
            } label: {
              Label(playlist.name, systemImage: "music.note.list")
            }
          }
          Button("New Playlist", systemImage: "plus") { create = true }
        } header: {
          Text(episode.title).textCase(nil)
        }
      }
      .navigationTitle("Add to Playlist")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel) { dismiss() }
        }
      }
      .sheet(isPresented: $create) {
        PlaylistNameSheet(title: "New Playlist", confirmation: "Create and Add") { name in
          try model.library.createPlaylist(named: name, containing: episode)
          dismiss()
        }
      }
    }
  }
}

struct PlaylistNameSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.horizontalSizeClass) private var sizeClass
  @FocusState private var editing: Bool
  @State private var name: String
  @State private var error: String?
  let title: LocalizedStringKey
  let confirmation: LocalizedStringKey
  let save: (String) throws -> Void

  init(
    title: LocalizedStringKey,
    confirmation: LocalizedStringKey,
    initialName: String = "",
    save: @escaping (String) throws -> Void
  ) {
    self.title = title
    self.confirmation = confirmation
    self.save = save
    _name = State(initialValue: initialName)
  }

  var body: some View {
    NavigationStack {
      Form {
        TextField("Playlist name", text: $name)
          .focused($editing)
          .textInputAutocapitalization(.words)
          .submitLabel(.done)
          .onSubmit(submit)
        if let error {
          InlineIssue(title: "Couldn’t Save Playlist", detail: error)
        }
      }
      .navigationTitle(title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel) { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(confirmation, action: submit)
            .disabled(trimmed.isEmpty)
        }
      }
    }
    .onAppear { editing = true }
    .presentationSizing(.form)
    .presentationDetents(sizeClass == .compact ? [.medium, .large] : [.large])
  }

  private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

  private func submit() {
    guard !trimmed.isEmpty else { return }
    do {
      try save(trimmed)
      dismiss()
    } catch {
      self.error = error.localizedDescription
    }
  }
}
