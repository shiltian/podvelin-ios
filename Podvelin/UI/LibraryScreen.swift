import SwiftData
import SwiftUI

enum LibraryQuery {
  static let followedShows = FetchDescriptor<Show>(
    predicate: #Predicate { $0.followedAt != nil },
    sortBy: [SortDescriptor(\.followedAt, order: .reverse)])
  static let savedEpisodes = FetchDescriptor<Episode>(
    predicate: #Predicate { $0.savedAt != nil },
    sortBy: [SortDescriptor(\.savedAt, order: .reverse)])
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
  @Environment(PodvelinModel.self) private var model
  @Query(LibraryQuery.followedShows) private var shows: [Show]
  @Query(LibraryQuery.savedEpisodes) private var saved: [Episode]
  @Query(LibraryQuery.downloads) private var downloads: [Download]
  @Query(LibraryQuery.playlists) private var playlists: [Playlist]
  @State private var create = false
  @State private var followsByURL = false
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
        Button("New Playlist", systemImage: "plus", action: { create = true })
      } header: {
        Text("Playlists")
      }
    }
    .scrollContentBackground(.hidden)
    .background(PodvelinStyle.background.ignoresSafeArea())
    .navigationTitle("Library")
    .toolbar {
      if shows.isEmpty {
        Button("Find Podcasts", systemImage: "plus", action: openSearch)
      }
      Menu("More", systemImage: "ellipsis") {
        Button("Follow a Show by URL…", systemImage: "link") { followsByURL = true }
      }
    }
    .sheet(isPresented: $create) {
      PlaylistNameSheet(title: "New Playlist", confirmation: "Create") { name in
        try model.library.createPlaylist(named: name)
      }
    }
    .sheet(isPresented: $followsByURL) { FollowByURLSheet() }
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

/// As on Apple Podcasts, Followed lists the shows you follow, and All adds those you don't
/// with an episode you saved or downloaded.
struct ShowsScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Query(LibraryQuery.followedShows) private var followed: [Show]
  @Query(LibraryQuery.savedEpisodes) private var saved: [Episode]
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
    let downloaded = Set(downloads.compactMap { $0.episode?.show?.id })
    LibraryCollection(title: "Shows") {
      Picker("Shows", selection: $scope) {
        Text("Followed").tag(Scope.followed)
        Text("All").tag(Scope.all)
      }
      .pickerStyle(.segmented)
      .listRowSeparator(.hidden)
      .listRowBackground(Color.clear)

      if shows.isEmpty {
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
      } else {
        ForEach(shows) { show in
          ShowRow(show: show.metadata)
            .contextMenu {
              Button("Show Settings", systemImage: "gearshape") {
                model.sheet = .showSettings(show)
              }
              // As on Apple Podcasts, touching and holding a show offers to remove its downloads.
              if downloaded.contains(show.id) {
                RemoveDownloadsButton(show: show, confirming: $removesDownloads)
              }
            }
        }
      }
    }
    .removeDownloadsConfirmation(for: $removesDownloads)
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
  @Query(LibraryQuery.history) private var episodes: [Episode]

  var body: some View {
    LibraryCollection(title: "History") {
      if episodes.isEmpty {
        ContentUnavailableView(
          "No Listening History", systemImage: "clock",
          description: Text("Episodes appear here as you listen.")
        )
      } else {
        ForEach(episodes) { episode in
          EpisodeCell(episode: episode)
            .swipeActions {
              Button("Delete", systemImage: "trash", role: .destructive) {
                model.perform { try model.library.removeFromHistory(episode) }
              }
            }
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
      } else {
        ForEach(downloads) { download in
          if let episode = download.episode {
            VStack(alignment: .leading, spacing: 4) {
              EpisodeCell(episode: episode)
              DownloadStatusLabel(download: download)
            }
            .padding(.vertical, 4)
            // As on Apple Podcasts, a swipe of any length only shows Remove Download, so the
            // episode stays on the device until you tap it. Not destructive, so the row stays
            // if the download is playing and can't go.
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
        if let progress = model.downloads.progress(for: download) {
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
  let title: LocalizedStringKey
  @ViewBuilder let content: Content

  var body: some View {
    List {
      content
    }
    .listStyle(.plain)
    .scrollContentBackground(.hidden)
    .background(PodvelinStyle.background.ignoresSafeArea())
    .navigationTitle(title)
  }
}

struct PlaylistsScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Query(LibraryQuery.playlists) private var playlists: [Playlist]
  @State private var create = false

  var body: some View {
    LibraryCollection(title: "Playlists") {
      if playlists.isEmpty {
        ContentUnavailableView(
          "No Playlists", systemImage: "text.badge.plus",
          description: Text("Create a playlist to arrange episodes in your own order.")
        )
      } else {
        ForEach(playlists) { PlaylistRow(playlist: $0) }
      }
    }
    .toolbar {
      Button("New Playlist", systemImage: "plus") { create = true }
    }
    .sheet(isPresented: $create) {
      PlaylistNameSheet(title: "New Playlist", confirmation: "Create") { name in
        try model.library.createPlaylist(named: name)
      }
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
