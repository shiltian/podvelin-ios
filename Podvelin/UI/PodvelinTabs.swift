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
  @State private var selection = PodvelinTab.home
  @State private var showsPlayer = false
  @Namespace private var playerTransition

  var body: some View {
    @Bindable var model = model
    let hasPlayer = model.playback.currentEpisode != nil
    TabView(selection: $selection) {
      Tab("Home", systemImage: "house", value: .home) {
        NavigationStack {
          HomeScreen(openSearch: { selection = .search })
            .podvelinDestinations()
        }
      }
      Tab("Library", systemImage: "books.vertical", value: .library) {
        NavigationStack {
          LibraryScreen(openSearch: { selection = .search })
            .podvelinDestinations()
        }
      }
      Tab("Search", systemImage: "magnifyingglass", value: .search, role: .search) {
        SearchScreen()
      }
    }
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
    .sheet(item: $model.sheet) { sheet in
      switch sheet {
      case .addToPlaylist(let episode):
        PlaylistPicker(episode: episode)
      case .transcript(let episode):
        EpisodeTranscript(episode: episode)
      case .settings:
        SettingsScreen()
      case .showSettings(let show):
        ShowSettingsScreen(show: show)
      }
    }
    .podvelinIssueAlert(enabled: model.sheet == nil && !showsPlayer)
    .task { await model.downloads.reconcile() }
    .task(id: scenePhase == .active ? model.library.followedShows.map(\.id) : nil) {
      if scenePhase == .active { await model.loadNewEpisodes() }
    }
    .onChange(of: model.playback.currentEpisode?.id) { _, _ in
      model.showAutomation.scheduleMaintenance()
    }
    .onChange(of: model.playback.playedEpisodeIDs) { _, _ in
      model.showAutomation.scheduleMaintenance()
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background {
        checkpointInBackground()
        Task {
          await model.restorePlayback()
          await model.downloads.restore()
          await PodvelinDelegate.scheduleRefresh(ifNeeded: model.needsBackgroundRefresh)
        }
      }
      if phase == .active {
        Task { await model.downloads.reconcile() }
      }
    }
  }

  private func checkpointInBackground() {
    let application = UIApplication.shared
    let playback = model.playback
    var task = UIBackgroundTaskIdentifier.invalid
    let finish: @MainActor () -> Void = {
      guard task != .invalid else { return }
      let previous = task
      task = .invalid
      application.endBackgroundTask(previous)
    }
    task = application.beginBackgroundTask(withName: "Save playback", expirationHandler: finish)
    playback.checkpoint()
    Task {
      await playback.flushSaves()
      finish()
    }
  }
}

extension View {
  func podvelinIssueAlert(enabled: Bool = true) -> some View {
    modifier(PodvelinIssueAlert(enabled: enabled))
  }

  func podvelinDestinations() -> some View {
    navigationDestination(for: PodvelinRoute.self) { route in
      switch route {
      case .newEpisodes: HomeEpisodeCollection(scope: .newEpisodes)
      case .continuePlaying: HomeEpisodeCollection(scope: .continuePlaying)
      case .show(let show): ShowScreen(show: show)
      case .showEpisodes(let show): ShowScreen(show: show, scope: .allEpisodes)
      case .episode(let episode): EpisodeScreen(episode: episode)
      case .playlist(let id): PlaylistScreen(id: id)
      case .playlists: PlaylistsScreen()
      case .shows: FollowedShowsScreen()
      case .saved: SavedEpisodesScreen()
      case .downloads: DownloadsScreen()
      case .history: HistoryScreen()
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

struct EpisodeTranscript: View {
  @Environment(PodvelinModel.self) private var model
  @State private var cachedEpisode: PodcastEpisode?
  let episode: PodcastEpisode

  var body: some View {
    let current = model.playback.currentEpisode
    let latest = cachedEpisode ?? model.playback.latestEpisode(for: episode)
    let edition =
      (current?.id == episode.id ? current : nil) ?? model.downloads.offlineEpisode(id: episode.id)
      ?? latest
    let media = TranscriptMediaEdition(edition)
    let publisher = media.matches(TranscriptMediaEdition(latest)) ? latest : edition
    return TranscriptSheet(
      episode: edition, publisherEpisode: publisher,
      position: {
        guard let active = model.playback.currentEpisode, active.id == edition.id,
          media.matches(TranscriptMediaEdition(active))
        else { return nil }
        return model.playback.position
      },
      onSeek: { time in
        let active = model.playback.currentEpisode
        let target =
          (active?.id == edition.id ? active : nil)
          ?? model.downloads.offlineEpisode(id: edition.id)
          ?? latest
        guard media.matches(TranscriptMediaEdition(target)) else { return }
        model.seek(target, to: time)
      },
      localAudioURL: model.downloads.localURL(for: edition)
    )
    .id(publisher.transcriptSources)
    .id(media.identifier)
    .task(id: episode.id) {
      let known = await model.catalog.cachedEpisode(matching: episode)
      if !Task.isCancelled { cachedEpisode = known }
    }
  }
}
