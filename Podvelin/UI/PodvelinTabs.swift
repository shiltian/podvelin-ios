import SwiftData
import SwiftUI
import UIKit

private enum PodvelinTab: Hashable {
  case home
  case library
  case search
  case collection(PodvelinRoute)
}

struct PodvelinTabs: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.horizontalSizeClass) private var width
  @Environment(\.verticalSizeClass) private var height
  @Query(filter: #Predicate<Show> { $0.followedAt != nil }) private var followedShows: [Show]
  @State private var selection = PodvelinTab.home
  @State private var paths: [PodvelinTab: [PodvelinRoute]] = [:]
  @State private var showsPlayer = false
  @State private var playerStage: NowPlayingScreen.Stage?
  @State private var focusSearch = false
  /// Each window presents its own sheets.
  @State private var sheet: PodvelinSheet?
  @Namespace private var playerTransition

  private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

  // Rotating an iPad can animate the floating tab bar behind Now Playing.
  // Hide it at each tab's root until the player dismisses. The phone's zoom
  // transition needs the MiniPlayer to stay in the hierarchy.
  private var tabBarVisibility: Visibility { isPad && showsPlayer ? .hidden : .automatic }

  var body: some View {
    let hasPlayer = model.playback.currentEpisode != nil
    let supportsSidebar = width == .regular && height == .regular
    TabView(selection: $selection) {
      Tab("Home", systemImage: "house", value: .home) {
        stack(.home) { HomeScreen(openSearch: openSearch) }
      }
      Tab("Library", systemImage: "books.vertical", value: .library) {
        stack(.library) { LibraryScreen(openSearch: openSearch) }
      }
      Tab("Search", systemImage: "magnifyingglass", value: .search, role: .search) {
        SearchScreen(path: path(.search), focusSearch: $focusSearch)
          .toolbarVisibility(tabBarVisibility, for: .tabBar)
          .dynamicTypeSize(dynamicTypeSize)
          .tint(PodvelinStyle.accent)
      }
      // In a compact window even sidebar-only tabs would spill into a More tab.
      if supportsSidebar {
        TabSection("Collections") {
          collection("Shows", icon: "waveform", route: .shows)
          collection("New Episodes", icon: "play.square.stack", route: .newEpisodes)
          collection("Saved", icon: "bookmark", route: .saved)
          collection("Downloads", icon: "arrow.down.circle", route: .downloads)
          collection("History", icon: "clock.arrow.circlepath", route: .history)
          collection("Playlists", icon: "music.note.list", route: .playlists)
        }
        .tabPlacement(.sidebarOnly)
      }
    }
    .tabViewStyle(.sidebarAdaptable)
    // At accessibility sizes the system sidebar truncates even “Home” and “Shows”.
    // Limit only the sidebar labels and restore the requested size in each tab.
    .dynamicTypeSize(supportsSidebar ? min(dynamicTypeSize, .xxxLarge) : dynamicTypeSize)
    // The sidebar draws the selected label in white even in Dark Mode.
    .tint(
      supportsSidebar && colorScheme == .dark ? PodvelinStyle.sidebarTint : PodvelinStyle.accent
    )
    .onChange(of: supportsSidebar) { _, supported in
      guard !supported, case .collection(let route) = selection else { return }
      let tab: PodvelinTab = route == .newEpisodes ? .home : .library
      paths[tab] = [route] + (paths[selection] ?? [])
      selection = tab
    }
    .tabViewSearchActivation(.searchTabSelection)
    .tabBarMinimizeBehavior(
      hasPlayer && !dynamicTypeSize.isAccessibilitySize ? .onScrollDown : .never
    )
    .tabViewBottomAccessory(isEnabled: hasPlayer && tabBarVisibility != .hidden) {
      MiniPlayer { stage in
        playerStage = stage
        showsPlayer = true
      }
      .frame(maxWidth: 760)
      .matchedTransitionSource(id: NowPlayingScreen.transitionID, in: playerTransition)
    }
    .fullScreenCover(isPresented: $showsPlayer) {
      let player = NowPlayingScreen(stage: playerStage) { showsPlayer = false }
      if isPad {
        player
      } else {
        player.navigationTransition(
          .zoom(sourceID: NowPlayingScreen.transitionID, in: playerTransition))
      }
    }
    .onChange(of: hasPlayer) { _, hasPlayer in
      if !hasPlayer { showsPlayer = false }
    }
    .modifier(QueueFeedback())
    .podvelinSheets(presenting: !showsPlayer)
    .podvelinIssueAlert(enabled: sheet == nil && !showsPlayer)
    .task(id: scenePhase == .active ? followedShows.map(\.id) : nil) {
      guard scenePhase == .active else { return }
      await model.downloads.reconcile()
      await model.refreshFollowedShows()
    }
    .onChange(of: scenePhase) { _, phase in
      guard phase == .background else { return }
      model.playback.checkpoint()
      Task {
        await PodvelinDelegate.scheduleRefresh(
          ifNeeded: model.automation.needsBackgroundRefresh)
      }
    }
    .onChange(of: model.pendingRoute, initial: true) {
      // The first window to see it takes it.
      guard let route = model.pendingRoute else { return }
      model.pendingRoute = nil
      sheet = nil
      navigate(to: route)
    }
    .environment(\.navigate, NavigateAction { navigate(to: $0) })
    .environment(\.sheet, $sheet)
  }

  private func openSearch() {
    paths[.search] = []
    focusSearch = true
    selection = .search
  }

  private func collection(_ name: LocalizedStringKey, icon: String, route: PodvelinRoute)
    -> some TabContent<PodvelinTab>
  {
    Tab(name, systemImage: icon, value: PodvelinTab.collection(route)) {
      stack(.collection(route)) { route.destination }
    }
  }

  private func stack<Root: View>(_ tab: PodvelinTab, @ViewBuilder root: () -> Root) -> some View {
    NavigationStack(path: path(tab)) {
      root().podvelinDestinations()
    }
    .toolbarVisibility(tabBarVisibility, for: .tabBar)
    .dynamicTypeSize(dynamicTypeSize)
    .tint(PodvelinStyle.accent)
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
  /// The sheet the window presents, over the player when it's open.
  @Entry var sheet: Binding<PodvelinSheet?> = .constant(nil)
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
    navigationDestination(for: PodvelinRoute.self) { $0.destination }
  }
}

extension PodvelinRoute {
  @MainActor @ViewBuilder fileprivate var destination: some View {
    switch self {
    case .newEpisodes: NewEpisodesScreen()
    case .continuePlaying: ContinuePlayingScreen()
    case .show(let show): ShowScreen(source: show)
    case .showEpisodes(let show): ShowEpisodesScreen(show: show)
    case .episode(let episode, let target): EpisodeScreen(episode: episode, target: target)
    case .playlist(let playlist): PlaylistScreen(playlist: playlist)
    case .playlists: PlaylistsScreen()
    case .shows: ShowsScreen()
    case .saved: SavedEpisodesScreen()
    case .downloads: DownloadsScreen()
    case .history: HistoryScreen()
    }
  }
}

/// Confirms Play Next and Add to Queue, which change nothing on screen. It follows the queue on
/// its own, so the tabs aren't redrawn with it.
private struct QueueFeedback: ViewModifier {
  @Environment(PodvelinModel.self) private var model

  func body(content: Content) -> some View {
    content.sensoryFeedback(trigger: model.playback.queue.queuedIDs) { previous, queued in
      queued.isSubset(of: previous) ? nil : .success
    }
  }
}

private struct PodvelinSheets: ViewModifier {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.sheet) private var sheet
  let presenting: Bool

  func body(content: Content) -> some View {
    content.sheet(item: presenting ? sheet : .constant(nil)) { sheet in
      switch sheet {
      case .addToPlaylist(let episode):
        PlaylistPicker(episode: episode)
      case .transcript(let episode, let target):
        EpisodeTranscript(episode: episode, target: target)
      case .showSettings(let show):
        ShowSettingsScreen(show: show)
      case .newPlaylist:
        PlaylistNameSheet(title: "New Playlist", confirmation: "Create") { name in
          try model.library.createPlaylist(named: name)
        }
      case .followByURL:
        FollowByURLSheet()
      }
    }
  }
}

private struct PodvelinIssueAlert: ViewModifier {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.openURL) private var openURL
  let enabled: Bool

  func body(content: Content) -> some View {
    content.alert(
      "Podvelin",
      isPresented: Binding(
        get: { enabled && model.issue != nil },
        set: { if !$0 && enabled { model.issue = nil } }
      )
    ) {
      if model.issue is NotificationPermissionDenied,
        let settings = URL(string: UIApplication.openNotificationSettingsURLString)
      {
        Button("Open Settings") { openURL(settings) }
      }
      Button("OK", role: .cancel) { model.issue = nil }
    } message: {
      Text(model.issue?.localizedDescription ?? "")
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
  /// Whether the transcript is embedded in Now Playing.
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
