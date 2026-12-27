import AVFoundation
import Foundation
import OSLog
import Observation
import SwiftData

enum PodvelinRoute: Hashable {
  case newEpisodes
  case continuePlaying
  case show(PodcastShow)
  /// All of a show's episodes that pass its filter.
  case showEpisodes(Show)
  /// An episode's page, whose play button plays what the row that opened it plays, such as
  /// the episode in its show, which then goes on.
  case episode(Episode, target: PlaybackTarget? = nil)
  case playlist(Playlist)
  case playlists
  case shows
  case saved
  case downloads
  case history

  /// Whether two routes open the same page. A show's page is the same whichever listing of
  /// the show opened it, such as a search result, which carries less of its description.
  func opensSamePage(as other: PodvelinRoute) -> Bool {
    switch (self, other) {
    case (.show(let shown), .show(let opened)): shown.id == opened.id
    default: self == other
    }
  }
}

enum PodvelinSheet: Identifiable {
  case addToPlaylist(Episode)
  /// An episode's transcript, which plays the episode as `target` does when you tap a line.
  case transcript(Episode, target: PlaybackTarget)
  case showSettings(Show)
  case newPlaylist
  case followByURL

  var id: String {
    switch self {
    case .addToPlaylist(let episode): "playlist-" + episode.id
    case .transcript(let episode, _): "transcript-" + episode.id
    case .showSettings(let show): "show-settings-" + show.id
    case .newPlaylist: "new-playlist"
    case .followByURL: "follow-by-url"
    }
  }
}

/// Connects the store, catalog, library, playback, and downloads, and coordinates the
/// actions that span them.
@MainActor
@Observable
final class PodvelinModel {
  private static let log = Logger(category: "Model")

  let container: ModelContainer
  let preferences: AppPreferences
  let catalog: PodcastService
  let library: Library
  let playback: PlaybackController
  let newEpisodes: EpisodeList
  let downloads: DownloadManager
  let automation: ShowAutomation
  let transcriber: Transcriber
  @ObservationIgnored private let watch: WatchLink

  /// What went wrong with something you did, until you've read it.
  var issue: (any Error)?
  /// A page a notification opens, until the tabs show it. At launch they aren't there yet.
  var pendingRoute: PodvelinRoute?
  /// Why followed shows couldn't all be refreshed when you last asked, until they are.
  private(set) var refreshIssue: String?
  @ObservationIgnored let background: BackgroundCatalog
  @ObservationIgnored private var showContinuations: [String: Task<Void, Never>] = [:]
  @ObservationIgnored private var preferenceUpdates: Task<Void, Never>?
  @ObservationIgnored private var episodeChanges: Task<Void, Never>?

  init() {
    let preferences = AppPreferences()
    let container: ModelContainer
    let isDurable: Bool
    do {
      container = try PodvelinStore.makeContainer()
      isDurable = true
    } catch {
      // Keep the app usable for this session in a temporary store. Nothing that retires or
      // deletes data the unreadable store still records runs until it opens again.
      Self.log.fault("Could not open the store: \(error.localizedDescription)")
      container = try! PodvelinStore.makeContainer(inMemory: true)
      isDurable = false
      issue = LibraryUnavailable()
    }
    let context = container.mainContext

    let support = URL.applicationSupportDirectory.appending(
      path: "Podvelin", directoryHint: .isDirectory)
    let library = Library(context: context, preferences: preferences)
    let streams = StreamCache()
    let downloads = DownloadManager(
      context: context,
      directory: support.appending(path: "Downloads", directoryHint: .isDirectory),
      streams: streams, ownsFiles: isDurable)
    let queue = PlaybackQueue(context: context, journal: isDurable ? .standard : nil)
    let playback = PlaybackController(
      queue: queue, preferences: preferences, streams: streams,
      localFile: { [downloads] in downloads.localURL(for: $0) },
      invalidateDownload: { [downloads] in downloads.invalidate($0, at: $1) })

    self.container = container
    self.preferences = preferences
    self.library = library
    self.downloads = downloads
    self.playback = playback
    let catalogStore = CatalogStore(context: context) { [queue] in queue.referencedEpisodeIDs }
    background = catalogStore.background
    catalog = PodcastService(container: container, store: catalogStore)
    newEpisodes = EpisodeList(context: context) { try EpisodeList.newEpisodes(in: $0) }
    newEpisodes.findNow()
    automation = ShowAutomation(
      context: context, library: library, downloads: downloads, playback: playback)
    transcriber = Transcriber(playback: playback, library: library)
    watch = WatchLink(playback: playback, newEpisodes: newEpisodes, context: context) {
      [automation] in automation.scheduleMaintenance()
    }
    preferenceUpdates = Task { [weak self, preferences] in
      var previous = preferences.values
      for await values in Observations({ preferences.values }) where values != previous {
        self?.applyPreferenceChanges(from: previous)
        previous = values
      }
    }
    // An episode that stops playing can leave a download to remove, or room for another.
    episodeChanges = Task { [playback, automation] in
      var previous = playback.currentEpisode?.id
      for await id in Observations({ playback.currentEpisode?.id }) where id != previous {
        automation.scheduleMaintenance()
        previous = id
      }
    }
    // What plays after a show's episodes follows a feed's changes to them, and only then.
    catalogStore.onEpisodesChange = { [weak self] id in
      guard let self, let show = try? storedShow(id: id) else { return }
      updateShowContinuation(show)
    }
    watch.onToggleSave = { [weak self] in self?.toggleSave($0) }
    watch.onLoadShow = { [weak self] show in
      guard let self else { return }
      try await refresh(open(show))
    }
    watch.onSetFollowed = { [weak self] show, isFollowed in
      guard let self else { return }
      if isFollowed {
        try await follow(show)
      } else if let stored = try? storedShow(id: show.id), stored.isFollowed {
        try self.library.toggleFollow(stored)
      }
    }
    watch.activate()
  }

  isolated deinit {
    preferenceUpdates?.cancel()
    episodeChanges?.cancel()
  }

  // MARK: Catalog

  var followedShows: [Show] { automation.followedShows }

  /// Refreshes followed shows' feeds, then applies automatic downloads and notifications. Only
  /// a refresh you ask for, which is forced, says that it failed.
  func refreshFollowedShows(force: Bool = false, automationOnly: Bool = false) async {
    let shows = followedShows.filter {
      !automationOnly || library.feedPreferences(for: $0).checksForUpdates
    }
    let failures = await catalog.refresh(shows.map(\.metadata), force: force)
    // Time alone releases episodes and ends their 30 days.
    await newEpisodes.update()
    guard !Task.isCancelled else { return }
    if force || (failures.isEmpty && !automationOnly) {
      refreshIssue = Self.refreshIssue(failures, of: shows.count)
    }
    await automation.reconcile()
  }

  static func refreshIssue(_ failures: [any Error], of count: Int) -> String? {
    guard !failures.isEmpty else { return nil }
    if failures.contains(where: { $0 as? PodcastServiceError == .offline }) {
      return PodcastServiceError.offline.localizedDescription
    }
    return failures.count == count
      ? String(localized: "Your shows couldn’t be refreshed. Try again in a moment.")
      : String(localized: "Some shows couldn’t be refreshed. Try again in a moment.")
  }

  /// Stores a show from search or an address and returns its record.
  func open(_ show: PodcastShow) async throws -> Show {
    let id = try await catalog.open(show)
    return try storedShow(id: id)
  }

  /// Loads a show's latest feed into the store and returns the show it belongs to, which
  /// for a show opened at an address the publisher moved is the show stored at the new one.
  @discardableResult
  func refresh(_ show: Show, force: Bool = false) async throws -> Show {
    let id = try await catalog.refresh(show.metadata, force: force)
    let current = id == show.id ? show : try storedShow(id: id)
    if current.isFollowed { automation.scheduleMaintenance() }
    return current
  }

  /// Follows a show from search as its page does: stores it, loads its feed, and follows the
  /// show the feed belongs to, so each listing of a show follows the same one. Returns it.
  @discardableResult
  func follow(_ listing: PodcastShow) async throws -> Show {
    let show = try await refresh(open(listing))
    if !show.isFollowed { try library.toggleFollow(show) }
    return show
  }

  /// Opens what a new-episode notification is about, or its show if the episode is gone.
  func open(_ release: ReleaseNotification) {
    let episode = release.episodeID.flatMap { container.mainContext.first(Episode.withID($0)) }
    if let episode {
      pendingRoute = .episode(episode)
    } else if let show = try? storedShow(id: release.showID) {
      pendingRoute = .show(show.metadata)
    }
  }

  func openFeed(at url: URL) async throws -> Show {
    let id = try await catalog.refreshFeed(at: url)
    return try storedShow(id: id)
  }

  private func storedShow(id: String) throws -> Show {
    guard let show = try container.mainContext.fetch(Show.withID(id)).first else {
      throw PodcastServiceError.invalidFeed
    }
    return show
  }

  // MARK: Playback

  /// Marks episodes played or unplayed. An episode marked played is done everywhere: shows
  /// and playlists that were at it continue after it, the player moves on from it, and it leaves the queue.
  func setPlayed(_ played: Bool, for episodes: [Episode], addingToHistory: Bool = false) {
    guard
      perform({ try library.setPlayed(played, for: episodes, addingToHistory: addingToHistory) })
    else { return }
    playback.episodesMarked(episodes, played: played)
    if played { playback.removeStreams(of: episodes) }
    // Any other show or playlist is brought up to date when it plays again.
    switch playback.queue.continuingContext {
    case .show(let id):
      if let show = try? storedShow(id: id) { updateShowContinuation(show) }
    case .playlist(let id):
      if let playlist = playlist(id: id) { updatePlaylistContinuation(playlist) }
    case .episode, nil: break
    }
  }

  /// Pauses or resumes a control's target when the player has it loaded, so the control
  /// does what it shows, and otherwise plays it.
  func playOrPause(_ target: PlaybackTarget) {
    if playback.isLoaded(target), resumes(target) {
      playback.togglePlayback()
    } else {
      play(target)
    }
  }

  /// Plays a target where it starts: an occurrence at its context's place or the episode's
  /// latest progress, and a show or playlist at its place or else its first episode.
  func play(_ target: PlaybackTarget) {
    switch target {
    case .episode(let episode):
      playback.play(episode)
    case .occurrence(let episode, let occurrence):
      play(PlaybackEntry(episode: episode, id: occurrence.entryID), in: occurrence.context)
    case .continuation(let continuation):
      if let context = continuation.context, context != .episode(continuation.episode.id) {
        resume(context)
      } else {
        playback.play(continuation.episode)
      }
    case .queued(let item):
      playback.selectQueueItem(item.id)
    case .place(let context):
      if resumePoint(for: context) != nil {
        resume(context)
      } else if let first = startingEntry(of: context) {
        play(first, in: context)
      }
    }
  }

  /// Plays an occurrence, and then what follows it in its show or playlist. A show can have
  /// thousands of episodes, so they're read once it has started.
  private func play(_ entry: PlaybackEntry, in context: PlaybackContextID) {
    switch context {
    case .episode:
      playback.play(entry.episode)
    case .show(let id):
      playback.play(entry, in: context)
      if let show = try? storedShow(id: id) { updateShowContinuation(show) }
    case .playlist(let id):
      guard let playlist = playlist(id: id) else { return }
      playback.play(
        context: context, entries: playbackEntries(for: playlist), startingAt: entry.id)
    }
  }

  private func resume(_ context: PlaybackContextID) {
    switch context {
    case .episode:
      playback.resume(context: context)
    case .show(let id):
      playback.resume(context: context)
      if let show = try? storedShow(id: id) { updateShowContinuation(show) }
    case .playlist(let id):
      playback.resume(
        context: context, entries: playlist(id: id).map { playbackEntries(for: $0) })
    }
  }

  /// The episode a target plays: the loaded one while it's loaded, otherwise the one it
  /// starts, as `play(_:)` chooses it.
  func episode(for target: PlaybackTarget) -> Episode? {
    if playback.isLoaded(target), resumes(target) { return playback.currentEpisode }
    switch target {
    case .episode(let episode), .occurrence(let episode, _): return episode
    case .continuation(let continuation): return continuation.episode
    case .queued(let item): return item.entry.episode
    case .place(let context):
      return resumePoint(for: context)?.entry.episode
        ?? startingEntry(of: context)?.episode
    }
  }

  /// The place a show's or playlist's Play resumes, if it does.
  func resumePoint(for context: PlaybackContextID) -> PlaybackResumePoint? {
    if case .show(let id) = context, let show = try? storedShow(id: id),
      !playback.resumes(show, in: library.orders(for: show).playback)
    {
      return nil
    }
    return playback.queue.resumePoint(for: context)
  }

  /// Whether playing a loaded target goes on with what's loaded.
  private func resumes(_ target: PlaybackTarget) -> Bool {
    guard case .place(let context) = target else { return true }
    return resumePoint(for: context) != nil
  }

  /// Where a show or playlist starts without a place: at its first episode in playback order
  /// that it isn't done with, or its first when it's done with them all.
  private func startingEntry(of context: PlaybackContextID) -> PlaybackEntry? {
    switch context {
    case .episode:
      return nil
    case .playlist(let id):
      let entries = playlist(id: id).map { playbackEntries(for: $0) } ?? []
      return entries.first { !$0.episode.isDone(in: context) } ?? entries.first
    case .show(let id):
      guard let show = try? storedShow(id: id) else { return nil }
      return show.startingEpisode(in: library.orders(for: show).playback)
        .map { PlaybackEntry(episode: $0) }
    }
  }

  /// A playlist's episodes in its playback order.
  private func playbackEntries(for playlist: Playlist) -> [PlaybackEntry] {
    library.items(in: playlist, order: playlist.playbackOrder).compactMap { item in
      item.episode.map { PlaybackEntry(episode: $0, id: item.id.uuidString) }
    }
  }

  /// Whether to offer an episode's transcript. One made on this iPhone counts once the
  /// transcript store reports it.
  func offersTranscript(for episode: Episode, hasDeviceCopy: Bool = false) -> Bool {
    TranscriptStore.offersTranscript(
      publisherSources: episode.transcriptSources,
      audio: downloads.localURL(for: episode) ?? loadedAudio(of: episode)?.url,
      hasDeviceCopy: hasDeviceCopy)
  }

  /// An edition of an episode's audio at hand, which a transcript can be made from: what the
  /// player loaded, or the download when it's that edition.
  func audio(of episode: Episode, in edition: TranscriptMediaEdition) -> AVURLAsset? {
    if let loaded = loadedAudio(of: episode) { return loaded }
    guard edition.identifier == episode.mediaEdition.identifier else { return nil }
    return downloads.localURL(for: episode).map { AVURLAsset(url: $0) }
  }

  private func loadedAudio(of episode: Episode) -> AVURLAsset? {
    playback.isCurrent(episode.id) ? playback.loadedAsset : nil
  }

  /// A label for a playback context, such as a playlist's name.
  func contextName(_ context: PlaybackContextID?) -> String? {
    switch context {
    case .playlist(let id): playlist(id: id)?.name
    case .show(let id): try? storedShow(id: id).title
    case .episode, nil: nil
    }
  }

  private func playlist(id: UUID) -> Playlist? {
    container.mainContext.first(Playlist.withID(id))
  }

  // MARK: Library edits

  @discardableResult
  func perform(_ action: () throws -> Void) -> Bool {
    do {
      try action()
      return true
    } catch {
      issue = error
      return false
    }
  }

  func editShowOrders(for show: Show, _ edit: () throws -> Void) {
    let previous = library.orders(for: show).playback
    guard perform(edit), previous != library.orders(for: show).playback else { return }
    updateShowContinuation(show)
  }

  /// Applies a change to a show's automatic downloads or notifications.
  func editFeedSettings(for show: Show, _ edit: @escaping () async throws -> Void) {
    Task {
      let previous = library.feedPreferences(for: show)
      do {
        try await edit()
      } catch {
        issue = error
        return
      }
      automation.scheduleMaintenance()
      let current = library.feedPreferences(for: show)
      if current != previous, current.checksForUpdates { _ = try? await refresh(show) }
    }
  }

  /// Edits a playlist's episodes or orders, and brings what plays after them up to date.
  func editPlaylist(_ playlist: Playlist, _ edit: () throws -> Void) throws {
    try edit()
    updatePlaylistContinuation(playlist)
  }

  private func updatePlaylistContinuation(_ playlist: Playlist) {
    playback.updateContinuation(
      for: .playlist(playlist.id),
      entries: PlaybackSequence(playbackEntries(for: playlist)))
  }

  func deletePlaylist(_ playlist: Playlist, continueEpisode: Bool) -> Bool {
    let context = PlaybackContextID.playlist(playlist.id)
    guard perform({ try library.deletePlaylist(playlist) }) else { return false }
    playback.removeContext(context, continueEpisode: continueEpisode)
    return true
  }

  /// Brings what plays after a show's episode up to date with the show, whose episodes are read
  /// off the main thread.
  private func updateShowContinuation(_ show: Show) {
    let id = show.id
    guard let record = playback.queue.record(for: .show(id)) else { return }
    let filter = record.filter ?? show.episodeFilter
    let order = library.orders(for: show).playback
    let isSerial = show.isSerial
    showContinuations[id]?.cancel()
    showContinuations[id] = Task { [background, playback] in
      let entries = try? await background.read {
        try EpisodeListing(showID: id, order: order, inSequence: isSerial)
          .playbackSequence(filter: filter, in: $0)
      }
      guard !Task.isCancelled, let entries else { return }
      playback.updateContinuation(for: .show(id), entries: entries)
    }
  }

  // MARK: Downloads

  /// Saves or unsaves an episode. Saving also downloads it, unless Download When Saving is off:
  /// as one you start, on any network. A download that's already here or on its way is kept,
  /// unless it's an automatic one waiting for another network, and the episode stays saved when
  /// its download can't finish, with the download to try again. An episode without a secure
  /// address is only saved.
  func toggleSave(_ episode: Episode) {
    guard perform({ try library.toggleSave(episode) }), episode.isSaved,
      preferences.values.downloadsWhenSaving, episode.hasSecureAudio
    else { return }
    download(episode)
  }

  func download(_ episode: Episode) {
    perform { try downloads.start(episode, pinned: playback.activeLocalURL) }
  }

  func removeDownload(_ download: Download) {
    playback.releaseDownload { $0.id == download.episode?.id }
    perform { try downloads.remove(download, pinned: playback.activeLocalURL) }
  }

  /// Removes a show's downloads and keeps automation from downloading them again.
  func removeDownloads(for show: Show) {
    playback.releaseDownload { $0.showID == show.id }
    perform {
      try downloads.removeDownloads(
        for: show, planned: automation.plannedDownloads(for: show),
        pinned: playback.activeLocalURL)
    }
  }

  // MARK: Preferences

  private func applyPreferenceChanges(from previous: AppPreferences.Values) {
    let current = preferences.values
    playback.applyAudioPreferences(from: previous)
    if current.downloads != previous.downloads { automation.scheduleMaintenance() }
    if current.downloads.automatic != previous.downloads.automatic {
      Task { await refreshFollowedShows(automationOnly: true) }
    }
    if current.showOrders.playback != previous.showOrders.playback,
      case .show(let id) = playback.queue.continuingContext, let show = try? storedShow(id: id),
      show.playbackOrder == nil
    {
      updateShowContinuation(show)
    }
  }
}

private struct LibraryUnavailable: LocalizedError {
  var errorDescription: String? {
    String(localized: "Your library couldn’t be opened. Changes in this session won’t be saved.")
  }
}
