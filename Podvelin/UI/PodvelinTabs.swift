import SwiftData
import SwiftUI
import UIKit

private enum PodvelinTab: Hashable {
  case home
  case library
  case search
}

struct PodvelinTabs: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Query(filter: #Predicate<Show> { $0.followedAt != nil }) private var followedShows: [Show]
  @State private var selection = PodvelinTab.home
  @State private var paths: [PodvelinTab: [PodvelinRoute]] = [:]
  @State private var showsPlayer = false
  @Namespace private var playerTransition

  var body: some View {
    @Bindable var model = model
    let hasPlayer = model.playback.currentEpisode != nil
    TabView(selection: $selection) {
      Tab("Home", systemImage: "house", value: .home) {
        NavigationStack(path: path(.home)) {
          HomeScreen(openSearch: { selection = .search })
            .podvelinDestinations()
        }
      }
      Tab("Library", systemImage: "books.vertical", value: .library) {
        NavigationStack(path: path(.library)) {
          LibraryScreen(openSearch: { selection = .search })
            .podvelinDestinations()
        }
      }
      Tab("Search", systemImage: "magnifyingglass", value: .search, role: .search) {
        SearchScreen(path: path(.search))
      }
    }
    // As on Apple Podcasts, selecting Search starts searching in a field at the bottom.
    .tabViewSearchActivation(.searchTabSelection)
    .tabBarMinimizeBehavior(
      hasPlayer && !dynamicTypeSize.isAccessibilitySize ? .onScrollDown : .never
    )
    .tabViewBottomAccessory(isEnabled: hasPlayer) {
      MiniPlayer { showsPlayer = true }
        .matchedTransitionSource(id: NowPlayingScreen.transitionID, in: playerTransition)
    }
    .fullScreenCover(isPresented: $showsPlayer) {
      NowPlayingScreen { showsPlayer = false }
        .navigationTransition(.zoom(sourceID: NowPlayingScreen.transitionID, in: playerTransition))
    }
    .onChange(of: hasPlayer) { _, hasPlayer in
      if !hasPlayer { showsPlayer = false }
    }
    .podvelinSheets(presenting: !showsPlayer)
    .podvelinIssueAlert(enabled: model.sheet == nil && !showsPlayer)
    .task(id: scenePhase == .active ? followedShows.map(\.id) : nil) {
      guard scenePhase == .active else { return }
      await model.downloads.reconcile()
      await model.refreshFollowedShows()
    }
    .onChange(of: model.playback.currentEpisode?.id) { _, _ in
      model.automation.scheduleMaintenance()
    }
    .onChange(of: scenePhase) { _, phase in
      guard phase == .background else { return }
      model.playback.checkpoint()
      Task {
        await PodvelinDelegate.scheduleRefresh(
          ifNeeded: model.automation.needsBackgroundRefresh)
      }
    }
    .environment(\.navigate, NavigateAction { navigate(to: $0) })
  }

  private func path(_ tab: PodvelinTab) -> Binding<[PodvelinRoute]> {
    Binding {
      paths[tab] ?? []
    } set: {
      paths[tab] = $0
    }
  }

  /// Closes the player and shows a page on the selected tab, unless it's already showing.
  private func navigate(to route: PodvelinRoute) {
    showsPlayer = false
    if let shown = paths[selection]?.last, shown.opensSamePage(as: route) { return }
    paths[selection, default: []].append(route)
  }
}

/// Shows a page on the selected tab, closing the player first when it's open.
struct NavigateAction: Sendable {
  private let handler: @MainActor @Sendable (PodvelinRoute) -> Void

  init(_ handler: @escaping @MainActor @Sendable (PodvelinRoute) -> Void) {
    self.handler = handler
  }

  @MainActor func callAsFunction(_ route: PodvelinRoute) { handler(route) }
}

extension EnvironmentValues {
  @Entry var navigate = NavigateAction { _ in }
}

extension View {
  func podvelinIssueAlert(enabled: Bool = true) -> some View {
    modifier(PodvelinIssueAlert(enabled: enabled))
  }

  /// Presents the app's sheets, such as Add to Playlist, from here while `presenting`. The
  /// tabs present them, and the player while it's open over the tabs.
  func podvelinSheets(presenting: Bool) -> some View {
    modifier(PodvelinSheets(presenting: presenting))
  }

  func podvelinDestinations() -> some View {
    navigationDestination(for: PodvelinRoute.self) { route in
      switch route {
      case .newEpisodes: HomeEpisodeCollection(scope: .newEpisodes)
      case .continuePlaying: HomeEpisodeCollection(scope: .continuePlaying)
      case .show(let show): ShowScreen(source: show)
      case .showEpisodes(let show): ShowEpisodesScreen(show: show)
      case .episode(let episode, let target): EpisodeScreen(episode: episode, target: target)
      case .playlist(let playlist): PlaylistScreen(playlist: playlist)
      case .playlists: PlaylistsScreen()
      case .shows: FollowedShowsScreen()
      case .saved: SavedEpisodesScreen()
      case .downloads: DownloadsScreen()
      case .history: HistoryScreen()
      }
    }
  }
}

private struct PodvelinSheets: ViewModifier {
  @Environment(PodvelinModel.self) private var model
  let presenting: Bool

  func body(content: Content) -> some View {
    @Bindable var model = model
    content.sheet(item: presenting ? $model.sheet : .constant(nil)) { sheet in
      switch sheet {
      case .addToPlaylist(let episode):
        PlaylistPicker(episode: episode)
      case .transcript(let episode, let target):
        EpisodeTranscript(episode: episode, target: target)
      case .showSettings(let show):
        ShowSettingsScreen(show: show)
      }
    }
  }
}

private struct PodvelinIssueAlert: ViewModifier {
  @Environment(PodvelinModel.self) private var model
  let enabled: Bool

  func body(content: Content) -> some View {
    content.alert(
      "Podvelin",
      isPresented: Binding(
        get: { enabled && model.issue != nil },
        set: { if !$0 && enabled { model.issue = nil } }
      )
    ) {
      Button("OK", role: .cancel) { model.issue = nil }
    } message: {
      Text(model.issue ?? "")
    }
  }
}

/// The transcript for the edition that plays: what the player loaded, otherwise the
/// downloaded file when there is one.
struct EpisodeTranscript: View {
  @Environment(PodvelinModel.self) private var model
  let episode: Episode
  /// What tapping a line plays when the episode isn't loaded.
  var target: PlaybackTarget? = nil
  /// Whether it shows in Now Playing, above the controls, rather than in a sheet.
  var inPlayer = false

  var body: some View {
    let playback = model.playback
    let edition =
      (playback.isCurrent(episode.id) ? playback.loadedEdition : nil) ?? episode.mediaEdition
    let publisher = episode.metadata
    let played = PodcastEpisode(
      id: publisher.id, showID: publisher.showID, showTitle: publisher.showTitle,
      title: publisher.title, summary: publisher.summary, audioURL: edition.audioURL,
      artworkURL: publisher.artworkURL, publishedAt: publisher.publishedAt,
      duration: edition.duration, transcriptSources: publisher.transcriptSources)
    TranscriptSheet(
      episode: played, publisherEpisode: publisher,
      audio: model.audio(of: episode, in: edition),
      duration: playback.isCurrent(episode.id) && playback.loadedAsset != nil
        ? playback.duration : nil,
      language: episode.show?.language, transcriber: model.transcriber,
      position: { playback.isCurrent(episode.id, playing: edition) ? playback.position : nil },
      onSeek: { time in
        playback.seek(episode, to: time, in: edition) {
          model.play((target ?? .episode(episode)).lasting)
        }
      },
      inPlayer: inPlayer
    )
    // Other media loading under the open transcript starts it over, as its times may no
    // longer apply.
    .id(edition.identifier)
  }
}
