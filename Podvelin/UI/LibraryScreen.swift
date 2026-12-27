import SwiftData
import SwiftUI

enum LibraryQuery {
  static let followedShows = FetchDescriptor<Show>(
    predicate: #Predicate { $0.followedAt != nil },
    sortBy: [SortDescriptor(\.followedAt, order: .reverse)])
  static let savedEpisodes = FetchDescriptor<Episode>(
    predicate: #Predicate { $0.savedAt != nil },
    sortBy: [SortDescriptor(\.savedAt, order: .reverse)])
  /// The saved episodes with only their shows and when you saved them read, not their notes.
  static let savedEpisodeDates = {
    var saved = FetchDescriptor<Episode>(predicate: #Predicate { $0.savedAt != nil })
    saved.propertiesToFetch = [\.savedAt]
    saved.relationshipKeyPathsForPrefetching = [\.show]
    return saved
  }()
  static let history = FetchDescriptor<Episode>(
    predicate: #Predicate { $0.lastListenedAt != nil && !$0.isHiddenFromHistory },
    sortBy: [SortDescriptor(\.lastListenedAt, order: .reverse)])
  static let downloads = FetchDescriptor<Download>(
    sortBy: [SortDescriptor(\.requestedAt, order: .reverse)])
  static let playlists = FetchDescriptor<Playlist>(sortBy: [SortDescriptor(\.createdAt)])

  /// The shows Library → Shows → All lists, each once: those you follow, then those you
  /// don't with an episode saved or downloaded, the most recently saved or downloaded first.
  static func allShows(followed: [Show], saved: [Episode], downloads: [Download]) -> [Show] {
    var others: [String: (show: Show, date: Date)] = [:]
    func keep(_ show: Show?, at date: Date?) {
      guard let show, !show.isFollowed, let date else { return }
      if let kept = others[show.id], kept.date >= date { return }
      others[show.id] = (show, date)
    }
    for episode in saved { keep(episode.show, at: episode.savedAt) }
    for download in downloads where download.status == .available {
      keep(download.episode?.show, at: download.requestedAt)
    }
    let rest = others.values.sorted {
      $0.date != $1.date
        ? $0.date > $1.date
        : $0.show.title.localizedStandardCompare($1.show.title) == .orderedAscending
    }
    return followed + rest.map(\.show)
  }
}

struct LibraryScreen: View {
  @Environment(\.horizontalSizeClass) private var sizeClass
  @Environment(PodvelinModel.self) private var model
  @Environment(\.sheet) private var sheet
  @Query(LibraryQuery.followedShows) private var shows: [Show]
  @Query(LibraryQuery.savedEpisodeDates) private var saved: [Episode]
  @Query(LibraryQuery.downloads) private var downloads: [Download]
  @Query(LibraryQuery.playlists) private var playlists: [Playlist]
  let openSearch: () -> Void

  var body: some View {
    List {
      if let error = model.playback.persistenceError {
        InlineIssue(title: "Playback Storage Unavailable", detail: error)
          .listRowBackground(Color.clear)
      }

      Section {
        link("Shows", icon: "waveform", count: shows.count, route: .shows)
        link("Saved", icon: "bookmark", count: saved.count, route: .saved)
        link("Downloads", icon: "arrow.down.circle", count: downloads.count, route: .downloads)
        link("History", icon: "clock.arrow.circlepath", route: .history)
      }

      Section {
        ForEach(playlists.prefix(6)) { PlaylistRow(playlist: $0) }
        if playlists.count > 6 {
          NavigationLink("All Playlists", value: PodvelinRoute.playlists)
        }
        Button("New Playlist", systemImage: "plus", action: { sheet.wrappedValue = .newPlaylist })
      } header: {
        Text("Playlists")
      }
    }
    .scrollContentBackground(.hidden)
    .podcastListWidth()
    .background(PodvelinStyle.background.ignoresSafeArea())
    .navigationTitle("Library")
    .navigationBarTitleDisplayMode(sizeClass == .regular ? .inline : .automatic)
    .toolbar {
      if shows.isEmpty {
        Button("Find Podcasts", systemImage: "plus", action: openSearch)
      }
      Menu("More", systemImage: "ellipsis") {
        Button("Follow a Show by URL…", systemImage: "link") { sheet.wrappedValue = .followByURL }
      }
    }
  }

  private func link(
    _ title: LocalizedStringKey, icon: String, count: Int? = nil, route: PodvelinRoute
  ) -> some View {
    NavigationLink(value: route) {
      HStack(spacing: 12) {
        CollectionIcon(symbol: icon)
        Text(title).font(.body.weight(.medium))
        Spacer(minLength: 0)
        if let count, count > 0 {
          Text(count.formatted()).foregroundStyle(.secondary).monospacedDigit()
        }
      }
    }
  }
}

private struct CollectionIcon: View {
  let symbol: String

  var body: some View {
    Image(systemName: symbol)
      .font(.body.weight(.medium))
      .foregroundStyle(PodvelinStyle.accent)
      .frame(width: 34, height: 34)
      .background(PodvelinStyle.accent.opacity(0.10), in: .rect(cornerRadius: 9))
      .accessibilityHidden(true)
  }
}

/// Shared by the Shows grid and the horizontal shelf on Home.
struct ShowTile: View {
  let show: Show
  @Binding var removesDownloads: Show?

  var body: some View {
    NavigationLink(value: PodvelinRoute.show(show.metadata)) {
      VStack(alignment: .leading, spacing: 5) {
        PodcastArtwork(url: show.artworkURL, title: show.title, corner: 14)
        Text(show.title)
          .font(.subheadline.weight(.semibold))
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
        if !show.author.isEmpty {
          Text(show.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
      }
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .combine)
    .contextMenu { ShowActions(show: show, removesDownloads: $removesDownloads) }
  }
}

/// Followed lists the shows you follow, and All adds those you don't with an episode you saved
/// or downloaded.
struct ShowsScreen: View {
  @Environment(\.horizontalSizeClass) private var sizeClass
  @Environment(\.dynamicTypeSize) private var typeSize
  @Query(LibraryQuery.followedShows) private var followed: [Show]
  @Query(LibraryQuery.savedEpisodeDates) private var saved: [Episode]
  @Query(LibraryQuery.downloads) private var downloads: [Download]
  @SceneStorage("library-shows-scope") private var scope = Scope.followed
  @State private var removesDownloads: Show?

  private enum Scope: String {
    case followed, all
  }

  var body: some View {
    let shows =
      scope == .followed
      ? followed : LibraryQuery.allShows(followed: followed, saved: saved, downloads: downloads)
    let picker = Picker("Shows", selection: $scope) {
      Text("Followed").tag(Scope.followed)
      Text("All").tag(Scope.all)
    }
    .pickerStyle(.segmented)

    Group {
      if sizeClass == .regular && !typeSize.isAccessibilitySize {
        ScrollView {
          picker.frame(maxWidth: 420)
          if shows.isEmpty {
            emptyShows
          } else {
            LazyVGrid(
              columns: [GridItem(.adaptive(minimum: 156), spacing: 18, alignment: .topLeading)],
              spacing: 22
            ) {
              ForEach(shows) { show in
                ShowTile(show: show, removesDownloads: $removesDownloads)
              }
            }
            .padding(.top, 16)
          }
        }
        .contentMargins(.horizontal, PodvelinStyle.inset, for: .scrollContent)
        .navigationTitle("Shows")
      } else {
        LibraryCollection(title: "Shows") {
          picker
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
          if shows.isEmpty {
            emptyShows
              .listRowSeparator(.hidden)
          } else {
            ForEach(shows) { show in
              ShowRow(show: show.metadata)
                .contextMenu { ShowActions(show: show, removesDownloads: $removesDownloads) }
            }
          }
        }
      }
    }
    .removeDownloadsConfirmation(for: $removesDownloads)
  }

  @ViewBuilder private var emptyShows: some View {
    if scope == .followed {
      ContentUnavailableView(
        "No Followed Shows", systemImage: "waveform",
        description: Text("Follow a podcast to find it here.")
      )
    } else {
      ContentUnavailableView(
        "No Shows", systemImage: "waveform",
        description: Text("Follow a podcast, or save or download an episode, to find it here.")
      )
    }
  }
}

struct SavedEpisodesScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Query(LibraryQuery.savedEpisodes) private var episodes: [Episode]

  var body: some View {
    LibraryCollection(title: "Saved") {
      if episodes.isEmpty {
        ContentUnavailableView(
          "No Saved Episodes", systemImage: "bookmark",
          description: Text("Save an episode to keep it here.")
        )
        .listRowSeparator(.hidden)
      } else {
        ForEach(episodes) { episode in
          EpisodeCell(episode: episode, offersUnsave: true)
            .swipeActions {
              Button("Unsave", systemImage: "bookmark.slash", role: .destructive) {
                model.toggleSave(episode)
              }
            }
        }
      }
    }
  }
}

struct HistoryScreen: View {
  @Environment(PodvelinModel.self) private var model
  /// History only grows, so its episodes are read as their rows show.
  @State private var list: EpisodeList?

  var body: some View {
    LibraryCollection(title: "History") {
      if let list, let identifiers = list.identifiers {
        if identifiers.isEmpty {
          ContentUnavailableView(
            "No Listening History", systemImage: "clock",
            description: Text("Episodes appear here as you listen.")
          )
          .listRowSeparator(.hidden)
        }
        ForEach(identifiers, id: \.self) { HistoryRow(id: $0, list: list) }
      }
    }
    .onAppear {
      guard list == nil else { return }
      let history = EpisodeList(context: model.container.mainContext) {
        try EpisodeList.history(in: $0)
      }
      history.findNow()
      list = history
    }
  }
}

private struct HistoryRow: View {
  @Environment(PodvelinModel.self) private var model
  let id: PersistentIdentifier
  let list: EpisodeList

  var body: some View {
    let episode = list.episode(id)
    // Always one row, so the list doesn't read every episode to count its rows.
    VStack(spacing: 0) {
      if let episode { EpisodeCell(episode: episode) }
    }
    .swipeActions {
      if let episode {
        Button("Delete", systemImage: "trash", role: .destructive) {
          model.perform { try model.library.removeFromHistory(episode) }
          // The row leaves at once, as the swipe has it do.
          list.findNow()
        }
      }
    }
  }
}

struct DownloadsScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Query(LibraryQuery.downloads) private var downloads: [Download]

  var body: some View {
    LibraryCollection(title: "Downloads") {
      if downloads.isEmpty {
        ContentUnavailableView(
          "No Downloads", systemImage: "arrow.down.circle",
          description: Text("Download episodes for listening offline.")
        )
        .listRowSeparator(.hidden)
      } else {
        ForEach(downloads) { download in
          if let episode = download.episode {
            VStack(alignment: .leading, spacing: 4) {
              EpisodeCell(episode: episode)
              DownloadStatusLabel(download: download)
            }
            .padding(.vertical, 4)
            // A swipe of any length only shows Remove Download, so the episode stays on the
            // device until you tap it. Not destructive, so the row stays if the download is
            // playing and can't go.
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
              Button("Remove Download", systemImage: "trash") {
                model.removeDownload(download)
              }
              .tint(.red)
            }
          }
        }
      }
    }
    .task { await model.downloads.reconcile() }
  }
}

struct DownloadStatusLabel: View {
  @Environment(PodvelinModel.self) private var model
  let download: Download

  var body: some View {
    switch download.status {
    case .transferring:
      TimelineView(.periodic(from: .now, by: 1)) { _ in
        if let wait = model.downloads.networkWait(of: download) {
          Label {
            Text(wait.title)
          } icon: {
            Image(systemName: "arrow.down.circle.dotted")
          }
          .font(.footnote)
          .foregroundStyle(.secondary)
        } else if let progress = model.downloads.progress(for: download) {
          ProgressView(value: progress) {
            Text("Downloading").font(.footnote)
          }
        } else {
          ProgressView("Downloading").font(.footnote)
        }
      }
    case .available:
      // The row shows it.
      EmptyView()
    case .failed:
      VStack(alignment: .leading, spacing: 7) {
        DownloadFailureReason(download: download)
        if let episode = download.episode {
          Button("Retry Download") { model.download(episode) }
            .buttonStyle(.borderless)
            .font(.footnote.weight(.semibold))
        }
      }
    }
  }
}

/// Why a download failed.
struct DownloadFailureReason: View {
  let download: Download

  var body: some View {
    Label(
      download.failureReason ?? String(localized: "The download didn’t finish."),
      systemImage: "exclamationmark.circle"
    )
    .font(.footnote)
    .foregroundStyle(.secondary)
  }
}

struct LibraryCollection<Content: View>: View {
  @Environment(\.horizontalSizeClass) private var sizeClass
  let title: LocalizedStringKey
  @ViewBuilder let content: Content

  var body: some View {
    List {
      content
    }
    .podcastList()
    .navigationTitle(title)
    .navigationBarTitleDisplayMode(sizeClass == .regular ? .inline : .automatic)
  }
}

struct PlaylistsScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.sheet) private var sheet
  @Query(LibraryQuery.playlists) private var playlists: [Playlist]

  var body: some View {
    LibraryCollection(title: "Playlists") {
      if playlists.isEmpty {
        ContentUnavailableView(
          "No Playlists", systemImage: "text.badge.plus",
          description: Text("Create a playlist to arrange episodes in your own order.")
        )
        .listRowSeparator(.hidden)
      } else {
        ForEach(playlists) { PlaylistRow(playlist: $0) }
      }
    }
    .toolbar {
      Button("New Playlist", systemImage: "plus") { sheet.wrappedValue = .newPlaylist }
    }
  }
}

private struct PlaylistRow: View {
  @Environment(PodvelinModel.self) private var model
  let playlist: Playlist

  var body: some View {
    NavigationLink(value: PodvelinRoute.playlist(playlist)) {
      HStack(spacing: 12) {
        CollectionIcon(symbol: "music.note.list")
        VStack(alignment: .leading, spacing: 3) {
          Text(playlist.name).font(.body.weight(.medium))
          if let point = model.playback.resumePoint(for: .playlist(playlist.id)),
            point.position > 0
          {
            Text("\(point.entry.episode.title) · \(PodvelinStyle.time(point.position))")
              .font(.footnote)
              .foregroundStyle(.secondary)
              .lineLimit(2)
          } else {
            Text(playlist.items.count == 1 ? "1 episode" : "\(playlist.items.count) episodes")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
      }
    }
  }
}
