import Foundation
import Observation

enum PodvelinRoute: Hashable {
  case newEpisodes
  case continuePlaying
  case show(PodcastShow)
  case showEpisodes(PodcastShow)
  case episode(PodcastEpisode)
  case playlist(UUID)
  case playlists
  case shows
  case saved
  case downloads
  case history
}

enum PodvelinSheet: Identifiable {
  case addToPlaylist(PodcastEpisode)
  case transcript(PodcastEpisode)
  case showSettings(PodcastShow)

  var id: String {
    switch self {
    case .addToPlaylist(let episode): "playlist-" + episode.id
    case .transcript(let episode): "transcript-" + episode.id
    case .showSettings(let show): "show-settings-" + show.id
    }
  }
}

@MainActor
@Observable
final class PodvelinModel {
  let preferences: AppPreferences
  let catalog: PodcastService
  let library: LibraryStore
  let playback: PlaybackController
  let downloads: DownloadStore
  let showAutomation: ShowAutomation

  var sheet: PodvelinSheet?
  var issue: String?
  private(set) var playbackRestored = false
  private var newEpisodeSnapshot: (shows: [PodcastShow.ID], episodes: [PodcastEpisode]) = ([], [])
  private var showArtworkURLs: [PodcastShow.ID: URL] = [:]
  @ObservationIgnored private var restoration: Task<Void, Never>?
  @ObservationIgnored private var newEpisodeRequest = UUID()
  @ObservationIgnored private var ingestedFeeds: [PodcastShow.ID: Date] = [:]
  @ObservationIgnored private var resumeRequest = UUID()
  @ObservationIgnored private var preferenceUpdates: Task<Void, Never>?

  init() {
    let preferences = AppPreferences()
    let support = URL.applicationSupportDirectory.appending(
      path: "Podvelin", directoryHint: .isDirectory)
    let caches = URL.cachesDirectory.appending(path: "Podvelin", directoryHint: .isDirectory)
    self.preferences = preferences
    let library = LibraryStore(directory: support, preferences: preferences)
    let downloads = DownloadStore(
      directory: support.appending(path: "Downloads", directoryHint: .isDirectory))
    let playback = PlaybackController(
      preferences: preferences,
      localURL: { [downloads] in downloads.localURL(for: $0) },
      episodeByID: { [library] in library.episode(id: $0) },
      downloadedEpisode: { [downloads] in downloads.offlineEpisode(id: $0) },
      invalidateDownload: { [downloads] in downloads.invalidate($0, at: $1) }
    )
    self.library = library
    self.downloads = downloads
    self.playback = playback
    catalog = PodcastService(cacheDirectory: caches, identityDirectory: support) { showID in
      await downloads.restore()
      return library.episodeReferences(for: showID) + playback.episodeReferences(for: showID)
        + downloads.episodeReferences(for: showID)
    }
    showAutomation = ShowAutomation(library: library, downloads: downloads, playback: playback)
    preferenceUpdates = Task { [weak self, preferences] in
      var previous = preferences.values
      for await values in Observations({ preferences.values }) where values != previous {
        self?.applyPreferenceChanges(from: previous)
        previous = values
      }
    }
  }

  isolated deinit {
    preferenceUpdates?.cancel()
  }

  func restorePlayback() async {
    guard !playbackRestored else { return }
    if restoration == nil {
      restoration = Task {
        let previous = preferences.values
        async let libraryRestored: Void = library.restore()
        await playback.restore()
        await libraryRestored
        playback.applyAudioPreferences(from: previous)
        if library.loadError == nil {
          for point in playback.recent {
            if case .playlist(let id) = point.context, library.playlist(id: id) == nil {
              playback.removeContext(point.context)
            }
          }
        }
        playbackRestored = true
      }
    }
    await restoration?.value
    restoration = nil
  }

  func artworkURL(for show: PodcastShow) -> URL? {
    showArtworkURLs[show.id] ?? show.artworkURL
  }

  func rememberArtwork(from resolvedShow: PodcastShow, openedFrom source: PodcastShow) {
    guard let url = resolvedShow.artworkURL else { return }
    for id in [source.id, resolvedShow.id] where showArtworkURLs[id] != url {
      showArtworkURLs[id] = url
    }
  }

  func cachedFeed(for show: PodcastShow) async -> PodcastFeed? {
    await restorePlayback()
    guard let snapshot = await catalog.cachedFeed(for: show), !Task.isCancelled else { return nil }
    await rememberFeeds([snapshot])
    return snapshot.feed
  }

  func feed(for show: PodcastShow, refresh: Bool = false) async throws -> PodcastFeed {
    await restorePlayback()
    let snapshot = try await catalog.feed(for: show, refresh: refresh)
    try Task.checkCancellation()
    await rememberFeeds([snapshot])
    return snapshot.feed
  }

  func feed(at url: URL) async throws -> PodcastFeed {
    await restorePlayback()
    let snapshot = try await catalog.feed(at: url)
    try Task.checkCancellation()
    await rememberFeeds([snapshot])
    return snapshot.feed
  }

  func searchEpisodes(_ query: String) async throws -> [PodcastEpisode] {
    await restorePlayback()
    let tracked = library.trackedEpisodeIDs.union(playback.trackedEpisodeIDs)
    let result = try await catalog.searchEpisodes(query, tracking: tracked)
    try Task.checkCancellation()
    await rememberFeeds(result.metadata)
    return result.episodes
  }

  func searchCachedEpisodes(_ query: String) async -> [PodcastEpisode] {
    await restorePlayback()
    let tracked = library.trackedEpisodeIDs.union(playback.trackedEpisodeIDs)
    let result = await catalog.searchCachedEpisodes(query, tracking: tracked)
    guard !Task.isCancelled else { return [] }
    await rememberFeeds(result.metadata)
    return result.episodes
  }

  private func rememberFeeds(_ snapshots: [CatalogFeed]) async {
    let feeds = snapshots.compactMap { snapshot -> PodcastFeed? in
      let id = snapshot.feed.show.id
      guard ingestedFeeds[id].map({ $0 > snapshot.fetchedAt }) != true else { return nil }
      ingestedFeeds[id] = snapshot.fetchedAt
      return snapshot.feed
    }
    guard !feeds.isEmpty else { return }
    for feed in feeds { rememberArtwork(from: feed.show, openedFrom: feed.show) }
    playback.refreshEpisodeMetadata(from: feeds.lazy.flatMap(\.episodes))
    await perform { try await library.remember(feeds) }
  }

  var newEpisodes: [PodcastEpisode] {
    guard newEpisodeSnapshot.shows == library.followedShows.map(\.id) else { return [] }
    return newEpisodeSnapshot.episodes.filter { !playback.isPlayed($0) }
  }

  var needsBackgroundRefresh: Bool {
    downloads.hasAutomaticDownloads
      || library.followedShows.contains { library.feedPreferences(for: $0.id).checksForUpdates }
  }

  func loadNewEpisodes(refresh: Bool = false, automationOnly: Bool = false) async {
    await restorePlayback()
    guard !Task.isCancelled, library.loadError == nil else { return }
    let request = UUID()
    if !automationOnly { newEpisodeRequest = request }
    let followed = library.followedShows
    let preferences: [PodcastShow.ID: ShowFeedPreferences] = Dictionary(
      uniqueKeysWithValues: followed.compactMap { show in
        let preferences = library.feedPreferences(for: show.id)
        return preferences.checksForUpdates ? (show.id, preferences) : nil
      })
    let shows = automationOnly ? followed.filter { preferences[$0.id] != nil } : followed
    let showIDs = shows.map(\.id)
    let tracked = library.trackedEpisodeIDs.union(playback.trackedEpisodeIDs)
    await catalog.loadHome(
      for: shows, tracking: tracked, refresh: refresh, preferences: preferences
    ) {
      [self] snapshot in
      guard !Task.isCancelled, automationOnly || newEpisodeRequest == request else { return }
      await rememberFeeds(snapshot.metadata)
      guard !Task.isCancelled, automationOnly || newEpisodeRequest == request else { return }
      if !automationOnly, showIDs == library.followedShows.map(\.id),
        showIDs != newEpisodeSnapshot.shows || snapshot.episodes != newEpisodeSnapshot.episodes
      {
        newEpisodeSnapshot = (showIDs, snapshot.episodes)
      }
      await showAutomation.receive(snapshot.updates)
    }
    if !Task.isCancelled { await showAutomation.reconcile() }
  }

  func receiveShowFeed(_ feed: PodcastFeed) async {
    let settings = library.feedPreferences(for: feed.show.id)
    if let update = await catalog.automationUpdate(for: feed.show.id, preferences: settings),
      !Task.isCancelled
    {
      await showAutomation.receive([update])
    }
  }

  func editDownloadSettings(
    for show: PodcastShow, _ action: @escaping @MainActor () async throws -> Void
  ) {
    Task {
      await restorePlayback()
      let previous = library.feedPreferences(for: show.id)
      guard await perform(action) else { return }
      showAutomation.scheduleMaintenance()
      let current = library.feedPreferences(for: show.id)
      if current != previous, current.checksForUpdates,
        let feed = try? await self.feed(for: show)
      {
        await receiveShowFeed(feed)
      }
    }
  }

  private func applyPreferenceChanges(from previous: AppPreferences.Values) {
    let current = preferences.values
    guard current != previous else { return }
    playback.applyAudioPreferences(from: previous)
    if current.downloads != previous.downloads { showAutomation.scheduleMaintenance() }
    if current.downloads.automatic != previous.downloads.automatic {
      Task { await loadNewEpisodes(automationOnly: true) }
    }
    if current.showOrders.playback != previous.showOrders.playback,
      case .show(let id) = playback.context
    {
      Task {
        guard let feed = await catalog.cachedFeed(for: id)?.feed,
          !library.hasCustomPlaybackOrder(for: feed.show),
          previous.showOrders.resolved(for: feed.show).playback
            != library.orders(for: feed.show).playback
        else { return }
        playback.updateContinuation(for: .show(id), entries: playbackEntries(for: feed))
      }
    }
  }

  @discardableResult
  func perform(_ action: () async throws -> Void) async -> Bool {
    do {
      try await action()
      return true
    } catch {
      issue = error.localizedDescription
      return false
    }
  }

  func editLibrary(_ action: @escaping @MainActor () async throws -> Void) {
    Task { await perform(action) }
  }

  /// Pauses or resumes the player when the episode is already loaded. Every play control
  /// uses this so a playing episode shows and behaves the same on every screen.
  private func togglePlaybackIfCurrent(
    _ episode: PodcastEpisode, as occurrence: PlaybackOccurrence? = nil
  ) -> Bool {
    resumeRequest = UUID()
    guard playback.isCurrent(episode.id, as: occurrence) else { return false }
    playback.togglePlayback()
    return true
  }

  func playOrPause(_ episode: PodcastEpisode, resumingLatestProgress: Bool = false) {
    guard !togglePlaybackIfCurrent(episode) else { return }
    let progress = resumingLatestProgress ? playback.savedProgress(for: episode) : nil
    playback.play(episode, resumingAt: progress?.position)
  }

  func playOrPause(_ point: PlaybackResumePoint) async {
    guard !togglePlaybackIfCurrent(point.entry.episode, as: point.occurrence) else { return }
    await resume(point.context)
  }

  func playOrPause(_ continuation: PlaybackContinuation) async {
    guard !togglePlaybackIfCurrent(continuation.episode, as: continuation.occurrence) else {
      return
    }
    if let context = continuation.context {
      await resume(context)
    } else {
      playback.play(continuation.episode, resumingAt: continuation.position)
    }
  }

  func playOrPause(_ episode: PodcastEpisode, in feed: PodcastFeed) {
    let context = PlaybackContextID.show(feed.show.id)
    let occurrence = PlaybackOccurrence(context: context, entryID: episode.id)
    guard !togglePlaybackIfCurrent(episode, as: occurrence) else { return }
    playback.play(context: context, entries: playbackEntries(for: feed), startingAt: episode.id)
  }

  func playOrPause(_ entry: PlaylistEntry, in playlist: PodcastPlaylist) {
    let context = PlaybackContextID.playlist(playlist.id)
    let occurrence = PlaybackOccurrence(context: context, entryID: entry.id.uuidString)
    guard !togglePlaybackIfCurrent(entry.episode, as: occurrence) else { return }
    playback.play(
      context: context, entries: playbackEntries(for: playlist), startingAt: entry.id.uuidString)
  }

  /// The episode a show's Play or Resume button starts: its saved place, or else the first
  /// episode in the show's playback order.
  func showPlaybackTarget(_ show: PodcastShow, feed: PodcastFeed?) -> PodcastEpisode? {
    playback.resumePoint(for: .show(show.id))?.entry.episode
      ?? feed?.episodes(in: library.orders(for: show).playback).first
  }

  func isShowPlaying(_ show: PodcastShow, feed: PodcastFeed?) -> Bool {
    playback.context == .show(show.id)
      || showPlaybackTarget(show, feed: feed).map { playback.isCurrent($0.id) } == true
  }

  func playOrPause(_ show: PodcastShow, feed: PodcastFeed?) async {
    resumeRequest = UUID()
    if isShowPlaying(show, feed: feed) {
      playback.togglePlayback()
      return
    }
    let context = PlaybackContextID.show(show.id)
    guard let feed else {
      await resume(context)
      return
    }
    let entries = playbackEntries(for: feed)
    if playback.resumePoint(for: context) != nil {
      playback.resume(context: context, entries: entries)
    } else if let first = entries.first {
      playback.play(context: context, entries: entries, startingAt: first.id)
    }
  }

  func playbackEntries(for feed: PodcastFeed) -> [PlaybackEntry] {
    feed.episodes(in: library.orders(for: feed.show).playback).map { PlaybackEntry(episode: $0) }
  }

  func editShowOrders(
    for show: PodcastShow, feed: PodcastFeed? = nil,
    _ edit: @escaping @MainActor () async throws -> Void
  ) {
    Task {
      let previous = library.orders(for: show).playback
      let saved = await perform(edit)
      guard saved, previous != library.orders(for: show).playback else { return }
      let source: PodcastFeed?
      if let feed { source = feed } else { source = await catalog.cachedFeed(for: show)?.feed }
      if let source {
        playback.updateContinuation(for: .show(show.id), entries: playbackEntries(for: source))
      }
    }
  }

  func playbackEntries(for playlist: PodcastPlaylist) -> [PlaybackEntry] {
    library.entries(in: playlist, order: playlist.orders.playback).map {
      PlaybackEntry(episode: $0.episode, id: $0.id.uuidString)
    }
  }

  func resume(_ context: PlaybackContextID) async {
    let request = UUID()
    resumeRequest = request
    let entries: [PlaybackEntry]?
    switch context {
    case .show(let id):
      let current = (playback.context, playback.currentEntryID, playback.isPlaybackRequested)
      let snapshot = await catalog.cachedFeed(for: id)
      guard !Task.isCancelled, resumeRequest == request else { return }
      if let snapshot { await rememberFeeds([snapshot]) }
      guard current == (playback.context, playback.currentEntryID, playback.isPlaybackRequested)
      else { return }
      entries = snapshot.map { playbackEntries(for: $0.feed) }
    case .playlist(let id):
      entries = library.playlist(id: id).map { playbackEntries(for: $0) }
    case .episode:
      entries = nil
    }
    guard !Task.isCancelled, resumeRequest == request else { return }
    playback.resume(context: context, entries: entries)
  }

  func contextName(_ context: PlaybackContextID?) -> String? {
    switch context {
    case .playlist(let id):
      library.playlist(id: id)?.name
    case .show(let id):
      library.followedShows.first { $0.id == id }?.title
        ?? playback.currentEpisode.flatMap { $0.showID == id ? $0.showTitle : nil }
    case .episode, nil:
      nil
    }
  }

  func refreshQueue(for id: UUID) {
    guard let playlist = library.playlist(id: id) else { return }
    playback.updateContinuation(for: .playlist(id), entries: playbackEntries(for: playlist))
  }

  func add(_ episode: PodcastEpisode, to playlistID: UUID) async throws {
    try await library.addEpisode(episode, to: playlistID)
    refreshQueue(for: playlistID)
  }

  func download(_ episode: PodcastEpisode) {
    Task {
      await perform {
        try await downloads.start(episode, pinnedURL: { self.playback.activeLocalURL })
      }
    }
  }

  func removeDownload(_ download: EpisodeDownload) {
    Task {
      await perform {
        try await downloads.remove(download, pinnedURL: { self.playback.activeLocalURL })
      }
    }
  }

  func removeDownloads(for show: PodcastShow) {
    Task {
      await perform {
        try await downloads.removeDownloads(
          for: show.id, pendingAutomatic: showAutomation.plannedDownloadIDs(for: show.id),
          pinnedURL: { self.playback.activeLocalURL })
      }
    }
  }

  func seek(_ episode: PodcastEpisode, to time: TimeInterval) {
    guard playbackRestored else { return }
    if playback.currentEpisode?.id != episode.id {
      playback.play(episode)
    }
    playback.seek(to: time)
  }
}
