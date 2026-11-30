import SwiftUI

struct PlaylistScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let id: UUID
  @State private var rename = false
  @State private var confirmDeletion = false

  var body: some View {
    Group {
      if let playlist = model.library.playlist(id: id) {
        details(playlist)
          .sheet(isPresented: $rename) {
            PlaylistNameSheet(
              title: "Rename Playlist", confirmation: "Save", initialName: playlist.name
            ) {
              try await model.library.renamePlaylist(id, to: $0)
            }
          }
          .confirmationDialog(
            "Delete \(playlist.name)?",
            isPresented: $confirmDeletion,
            titleVisibility: .visible
          ) {
            if model.playback.context == .playlist(id) {
              Button("Delete and Keep Listening", role: .destructive) {
                delete(continueEpisode: true)
              }
            }
            Button("Delete Playlist", role: .destructive) { delete(continueEpisode: false) }
            Button("Cancel", role: .cancel) {}
          }
      } else {
        ContentUnavailableView("Playlist Unavailable", systemImage: "music.note.list")
      }
    }
    .background(PodvelinStyle.background.ignoresSafeArea())
  }

  private func details(_ playlist: PodcastPlaylist) -> some View {
    let entries = model.library.entries(in: playlist, order: playlist.orders.display)
    let context = PlaybackContextID.playlist(id)
    let resumePoint = model.playback.resumePoint(for: context)

    return List {
      if entries.isEmpty && resumePoint == nil {
        ContentUnavailableView(
          "No Episodes", systemImage: "text.badge.plus",
          description: Text("Use Add to Playlist from an episode’s menu.")
        )
        .listRowBackground(Color.clear)
      } else {
        resumeRow(playlist, point: resumePoint)
          .listRowBackground(Color.clear)
          .listRowSeparator(.hidden)

        Section("Episodes") {
          ForEach(entries) { entry in
            let current = model.playback.isCurrent(context: context, entryID: entry.id.uuidString)
            EpisodeRow(episode: entry.episode, isCurrent: current) {
              if current {
                model.playback.togglePlayback()
              } else {
                model.play(entry, in: playlist)
              }
            }
          }
          .onDelete { offsets in
            let ids = Set(offsets.map { entries[$0].id })
            Task {
              if await model.perform({ try await model.library.removeItems(ids, from: id) }) {
                model.refreshQueue(for: id)
              }
            }
          }
          .onMove { offsets, destination in
            if playlist.orders.display == .manual {
              move(from: offsets, to: destination, expectedItems: playlist.items)
            }
          }
          .moveDisabled(playlist.orders.display != .manual)
        }
      }
    }
    .listStyle(.plain)
    .scrollContentBackground(.hidden)
    .navigationTitle(playlist.name)
    .toolbar {
      if playlist.orders.display == .manual && !entries.isEmpty {
        ToolbarItem(placement: .topBarTrailing) {
          EditButton()
        }
      }
      ToolbarItem(placement: .topBarTrailing) {
        options(for: playlist)
      }
    }
  }

  private func options(for playlist: PodcastPlaylist) -> some View {
    Menu {
      OrderMenus(orders: playlist.orders, allowsManual: true) { field, order in
        Task {
          if await model.perform({
            try await model.library.setOrder(order, field: field, forPlaylist: id)
          }), field == .playback {
            model.refreshQueue(for: id)
          }
        }
      }
      Button("Rename Playlist", systemImage: "pencil") { rename = true }
      Button("Delete Playlist", systemImage: "trash", role: .destructive) {
        confirmDeletion = true
      }
    } label: {
      Label("Playlist Options", systemImage: "ellipsis.circle")
    }
  }

  private func resumeRow(_ playlist: PodcastPlaylist, point: PlaybackResumePoint?) -> some View {
    let current = point.map(model.playback.isCurrent) ?? false
    let state = current ? model.playback.controlState : .play
    return VStack(alignment: .leading, spacing: 10) {
      if let point {
        Text(point.entry.episode.title).font(.headline)
        Text("At \(PodvelinStyle.time(point.position))")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      Button {
        if let point {
          Task { await model.playOrPause(point) }
        } else {
          let entries = model.playbackEntries(for: playlist)
          if let first = entries.first {
            model.playback.play(context: .playlist(id), entries: entries, startingAt: first.id)
          }
        }
      } label: {
        PlaybackActionLabel(
          state: state,
          idleTitle: point == nil ? "Play Playlist" : "Resume",
          spinnerTint: PodvelinStyle.onAccent
        )
        .foregroundStyle(PodvelinStyle.onAccent)
      }
      .buttonStyle(.borderedProminent)
      .disabled(!model.playbackRestored)
      Text("Playback order: \(playlist.orders.playback.title)")
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
    .padding(.vertical, 8)
  }

  private func move(from offsets: IndexSet, to destination: Int, expectedItems: [PlaylistItem]) {
    Task {
      if await model.perform({
        try await model.library.moveItems(
          in: id, fromOffsets: offsets, toOffset: destination, expectedItems: expectedItems)
      }) {
        model.refreshQueue(for: id)
      }
    }
  }

  private func delete(continueEpisode: Bool) {
    Task {
      if await model.perform({ try await model.library.deletePlaylist(id) }) {
        model.playback.removeContext(.playlist(id), continueEpisode: continueEpisode)
        dismiss()
      }
    }
  }
}

struct PlaylistPicker: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @State private var create = false
  @State private var error: String?
  @State private var saving = false
  let episode: PodcastEpisode

  var body: some View {
    NavigationStack {
      List {
        if let error {
          InlineIssue(title: "Couldn’t Add Episode", detail: error)
        }
        Section {
          ForEach(model.library.playlists) { playlist in
            Button {
              saving = true
              Task {
                defer { saving = false }
                do {
                  try await model.add(episode, to: playlist.id)
                  dismiss()
                } catch {
                  self.error = error.localizedDescription
                }
              }
            } label: {
              Label(playlist.name, systemImage: "music.note.list")
            }
            .disabled(saving)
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
          try await model.library.createPlaylist(named: name, containing: episode)
          dismiss()
        }
      }
    }
  }
}

struct PlaylistNameSheet: View {
  @Environment(\.dismiss) private var dismiss
  @State private var name: String
  @State private var error: String?
  @State private var saving = false
  let title: LocalizedStringKey
  let confirmation: LocalizedStringKey
  let save: (String) async throws -> Void

  init(
    title: LocalizedStringKey,
    confirmation: LocalizedStringKey,
    initialName: String = "",
    save: @escaping (String) async throws -> Void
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
            .disabled(trimmed.isEmpty || saving)
        }
      }
    }
    .presentationDetents([.medium, .large])
  }

  private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

  private func submit() {
    let name = trimmed
    guard !name.isEmpty, !saving else { return }
    saving = true
    Task {
      defer { saving = false }
      do {
        try await save(name)
        dismiss()
      } catch {
        self.error = error.localizedDescription
      }
    }
  }
}
