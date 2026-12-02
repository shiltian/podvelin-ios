import Foundation
import OSLog
import Observation
import SwiftData

enum PodvelinRoute: Hashable {
  case newEpisodes
  case continuePlaying
  case show(PodcastShow)
  case showEpisodes(Show)
  case episode(Episode)
  case playlist(Playlist)
  case playlists
  case shows
  case saved
  case downloads
  case history
}

enum PodvelinSheet: Identifiable {
  case addToPlaylist(Episode)
  case transcript(Episode)
  case showSettings(Show)

  var id: String {
    switch self {
    case .addToPlaylist(let episode): "playlist-" + episode.id
    case .transcript(let episode): "transcript-" + episode.id
    case .showSettings(let show): "show-settings-" + show.id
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
  let downloads: DownloadManager
  let automation: ShowAutomation

  var sheet: PodvelinSheet?
  var issue: String?
  @ObservationIgnored private var preferenceUpdates: Task<Void, Never>?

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
      issue = String(
        localized: "Your library couldn’t be opened. Changes in this session won’t be saved.")
    }
    let context = container.mainContext

    let support = URL.applicationSupportDirectory.appending(
      path: "Podvelin", directoryHint: .isDirectory)
    let library = Library(context: context, preferences: preferences)
    let downloads = DownloadManager(
      context: context,
      directory: support.appending(path: "Downloads", directoryHint: .isDirectory),
      ownsFiles: isDurable)
    let queue = PlaybackQueue(context: context)
    let playback = PlaybackController(
      queue: queue, preferences: preferences,
      localFile: { [downloads] in downloads.localURL(for: $0) },
      invalidateDownload: { [downloads] in downloads.invalidate($0, at: $1) })

    self.container = container
    self.preferences = preferences
    self.library = library
    self.downloads = downloads
    self.playback = playback
    catalog = PodcastService(
      container: container,
      store: CatalogStore(context: context) { [queue] in queue.referencedEpisodeIDs })
    automation = ShowAutomation(
      context: context, library: library, downloads: downloads, playback: playback)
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

  // MARK: Catalog

  var followedShows: [Show] { automation.followedShows }

  /// Refreshes followed shows' feeds, then applies automatic downloads and notifications.
  func refreshFollowedShows(force: Bool = false, automationOnly: Bool = false) async {
    let shows = followedShows.filter {
      !automationOnly || library.feedPreferences(for: $0).checksForUpdates
    }
    await catalog.refresh(shows.map(\.metadata), force: force)
    guard !Task.isCancelled else { return }
    for show in shows { updateShowContinuation(show) }
    await automation.reconcile()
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
    updateShowContinuation(current)
    if current.isFollowed { automation.scheduleMaintenance() }
    return current
  }

  func openFeed(at url: URL) async throws -> Show {
    let id = try await catalog.refreshFeed(at: url)
    return try storedShow(id: id)
  }

  private func storedShow(id: String) throws -> Show {
    var descriptor = FetchDescriptor<Show>(predicate: #Predicate { $0.id == id })
    descriptor.fetchLimit = 1
    guard let show = try container.mainContext.fetch(descriptor).first else {
      throw PodcastServiceError.invalidFeed
    }
    return show
  }

  // MARK: Playback

  /// Pauses or resumes the player when the control's episode or place is already loaded,
  /// so each control shows and does the same as the player.
  private func togglePlayback(if loaded: Bool) -> Bool {
    guard loaded else { return false }
    playback.togglePlayback()
    return true
  }

  /// Marks episodes played or unplayed. An episode marked played is done everywhere: shows
  /// and playlists continue after it, and the player moves on from it.
  func setPlayed(_ played: Bool, for episodes: [Episode], addingToHistory: Bool = false) {
    guard
      perform({ try library.setPlayed(played, for: episodes, addingToHistory: addingToHistory) })
    else { return }
    if played { playback.moveOnIfMarkedPlayed() }
  }

  func playOrPause(_ episode: Episode) {
    guard !togglePlayback(if: playback.isCurrent(episode.id)) else { return }
    playback.play(episode)
  }

  func playOrPause(_ point: PlaybackResumePoint) {
    guard !togglePlayback(if: playback.isCurrent(point.occurrence)) else { return }
    resume(point.context)
  }

  func playOrPause(_ continuation: PlaybackContinuation) {
    guard !togglePlayback(if: playback.isCurrent(continuation)) else { return }
    if let context = continuation.context {
      resume(context)
    } else {
      playback.play(continuation.episode)
    }
  }

  func playOrPause(_ episode: Episode, in show: Show) {
    let context = PlaybackContextID.show(show.id)
    let occurrence = PlaybackOccurrence(context: context, entryID: episode.id)
    guard !togglePlayback(if: playback.isCurrent(episode.id, as: occurrence)) else { return }
    playback.play(context: context, entries: playbackEntries(for: show), startingAt: episode.id)
  }

  func playOrPause(_ item: PlaylistItem, in playlist: Playlist) {
    guard let episode = item.episode else { return }
    let context = PlaybackContextID.playlist(playlist.id)
    let occurrence = PlaybackOccurrence(context: context, entryID: item.id.uuidString)
    guard !togglePlayback(if: playback.isCurrent(episode.id, as: occurrence)) else { return }
    playback.play(
      context: context, entries: playbackEntries(for: playlist), startingAt: item.id.uuidString)
  }

  /// The episode a show's Play or Resume button starts: its saved place, or else the first
  /// episode in the show's playback order.
  func showPlaybackTarget(_ show: Show) -> Episode? {
    playback.queue.resumePoint(for: .show(show.id))?.entry.episode
      ?? show.episodes(in: library.orders(for: show).playback, limit: 1).first
  }

  /// Whether the show's Play or Resume button controls what the player has loaded. A saved
  /// place in the show is its own; without one, Play starts an episode the player may
  /// already have loaded from elsewhere.
  func isShowPlaying(_ show: Show) -> Bool {
    let context = PlaybackContextID.show(show.id)
    if playback.context == context { return true }
    guard playback.queue.resumePoint(for: context) == nil else { return false }
    return showPlaybackTarget(show).map { playback.isCurrent($0.id) } == true
  }

  func playOrPause(_ show: Show) {
    if isShowPlaying(show) {
      playback.togglePlayback()
      return
    }
    let context = PlaybackContextID.show(show.id)
    let entries = playbackEntries(for: show)
    if playback.queue.resumePoint(for: context) != nil {
      playback.resume(context: context, entries: entries)
    } else if let first = entries.first {
      playback.play(context: context, entries: entries, startingAt: first.id)
    }
  }

  func playOrPause(_ playlist: Playlist) {
    let context = PlaybackContextID.playlist(playlist.id)
    if let point = playback.queue.resumePoint(for: context) {
      playOrPause(point)
    } else if let first = playbackEntries(for: playlist).first {
      playback.play(
        context: context, entries: playbackEntries(for: playlist), startingAt: first.id)
    }
  }

  func resume(_ context: PlaybackContextID) {
    let entries: [PlaybackEntry]?
    switch context {
    case .show(let id): entries = (try? storedShow(id: id)).map(playbackEntries(for:))
    case .playlist(let id): entries = playlist(id: id).map(playbackEntries(for:))
    case .episode: entries = nil
    }
    playback.resume(context: context, entries: entries)
  }

  func playbackEntries(for show: Show) -> [PlaybackEntry] {
    show.episodes(in: library.orders(for: show).playback).map { PlaybackEntry(episode: $0) }
  }

  func playbackEntries(for playlist: Playlist) -> [PlaybackEntry] {
    library.items(in: playlist, order: playlist.playbackOrder).compactMap { item in
      item.episode.map { PlaybackEntry(episode: $0, id: item.id.uuidString) }
    }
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
    var descriptor = FetchDescriptor<Playlist>(predicate: #Predicate { $0.id == id })
    descriptor.fetchLimit = 1
    return try? container.mainContext.fetch(descriptor).first
  }

  // MARK: Library edits

  @discardableResult
  func perform(_ action: () throws -> Void) -> Bool {
    do {
      try action()
      return true
    } catch {
      issue = error.localizedDescription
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
        issue = error.localizedDescription
        return
      }
      automation.scheduleMaintenance()
      let current = library.feedPreferences(for: show)
      if current != previous, current.checksForUpdates { _ = try? await refresh(show) }
    }
  }

  func playlistChanged(_ playlist: Playlist) {
    playback.updateContinuation(
      for: .playlist(playlist.id), entries: playbackEntries(for: playlist))
  }

  func deletePlaylist(_ playlist: Playlist, continueEpisode: Bool) -> Bool {
    let context = PlaybackContextID.playlist(playlist.id)
    guard perform({ try library.deletePlaylist(playlist) }) else { return false }
    playback.removeContext(context, continueEpisode: continueEpisode)
    return true
  }

  private func updateShowContinuation(_ show: Show) {
    playback.updateContinuation(for: .show(show.id), entries: playbackEntries(for: show))
  }

  // MARK: Downloads

  func download(_ episode: Episode) {
    perform { try downloads.start(episode, pinned: playback.activeLocalURL) }
  }

  func removeDownload(_ download: Download) {
    perform { try downloads.remove(download, pinned: playback.activeLocalURL) }
  }

  /// Removes a show's downloads and keeps automation from downloading them again.
  func removeDownloads(for show: Show) {
    for episode in automation.plannedDownloads(for: show) { episode.skipsAutomaticDownload = true }
    perform { try downloads.removeDownloads(for: show, pinned: playback.activeLocalURL) }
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
      case .show(let id) = playback.context, let show = try? storedShow(id: id),
      show.playbackOrder == nil
    {
      updateShowContinuation(show)
    }
  }
}
