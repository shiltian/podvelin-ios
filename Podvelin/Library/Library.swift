import Foundation
import SwiftData

/// Follows, saved episodes, playlists, and per-show settings. Views read these records
/// with `@Query`; this type makes the changes and resolves settings against app defaults.
@MainActor
final class Library {
  let context: ModelContext
  private let preferences: AppPreferences

  init(context: ModelContext, preferences: AppPreferences) {
    self.context = context
    self.preferences = preferences
  }

  var downloadDefaults: DownloadDefaults { preferences.values.downloads }

  // MARK: Shows

  func toggleFollow(_ show: Show) throws {
    try commit {
      if show.isFollowed {
        show.followedAt = nil
      } else {
        let now = Date.now
        show.followedAt = now
        // Notifications start with episodes released after following again.
        if show.notifiesAfter != nil { show.notifiesAfter = now }
      }
    }
  }

  func orders(for show: Show) -> EpisodeOrders {
    let defaults = preferences.values.showOrders.resolved(for: show.metadata)
    return EpisodeOrders(
      display: show.displayOrder ?? defaults.display,
      playback: show.playbackOrder ?? defaults.playback)
  }

  func hasCustomOrders(for show: Show) -> Bool {
    show.displayOrder != nil || show.playbackOrder != nil
  }

  func setOrder(_ order: EpisodeOrder, field: EpisodeOrderField, for show: Show) throws {
    guard order != .manual else { throw LibraryError.invalidShowOrder }
    try commit {
      switch field {
      case .display: show.displayOrder = order
      case .playback: show.playbackOrder = order
      }
    }
  }

  /// Which of the show's episodes its page lists: the filter you chose, remembered as Apple
  /// Podcasts does, or else, as there, a followed show's unplayed episodes. A show you don't
  /// follow lists them all.
  func episodeFilter(for show: Show) -> EpisodeFilter {
    show.chosenEpisodeFilter ?? (show.isFollowed ? .unplayed : .all)
  }

  /// Remembers a filter you chose, All Episodes too, so it outlasts following and unfollowing.
  func setEpisodeFilter(_ filter: EpisodeFilter, for show: Show) throws {
    try commit { show.chosenEpisodeFilter = filter }
  }

  func clearOrders(for show: Show) throws {
    try commit {
      show.displayOrder = nil
      show.playbackOrder = nil
    }
  }

  /// The automatic download and notification settings in effect for a followed show.
  func feedPreferences(for show: Show) -> ShowFeedPreferences {
    guard let followedAt = show.followedAt else {
      return ShowFeedPreferences(downloads: .off, notifyAfter: nil)
    }
    var downloads = show.automaticDownloads ?? downloadDefaults.automatic
    // All New Episodes starts from whichever came later: enabling it or following.
    if downloads.policy == .allNew, followedAt > downloads.enabledAt {
      downloads = AutomaticDownloadRule(policy: .allNew, enabledAt: followedAt)
    }
    return ShowFeedPreferences(downloads: downloads, notifyAfter: show.notifiesAfter)
  }

  func removesPlayedDownloads(for show: Show?) -> Bool {
    show?.removesPlayedDownloads ?? downloadDefaults.removePlayed
  }

  func setAutomaticDownloadPolicy(_ policy: AutomaticDownloadPolicy?, for show: Show) throws {
    guard show.automaticDownloads?.policy != policy else { return }
    try commit {
      show.automaticDownloads = policy.map { AutomaticDownloadRule(policy: $0, enabledAt: .now) }
    }
  }

  func setRemovePlayedDownloads(_ enabled: Bool?, for show: Show) throws {
    try commit { show.removesPlayedDownloads = enabled }
  }

  /// Whether a show's episodes are transcribed as they play.
  func transcribesAutomatically(_ show: Show) -> Bool {
    show.transcribesAutomatically ?? transcribesByDefault
  }

  var transcribesByDefault: Bool { preferences.values.transcribesAutomatically }

  func setTranscribesAutomatically(_ enabled: Bool?, for show: Show) throws {
    try commit { show.transcribesAutomatically = enabled }
  }

  func setEpisodeNotifications(_ enabled: Bool, for show: Show) throws {
    guard !enabled || show.isFollowed else { return }
    try commit { show.notifiesAfter = enabled ? show.notifiesAfter ?? .now : nil }
  }

  // MARK: Episodes

  func toggleSave(_ episode: Episode) throws {
    try commit { episode.savedAt = episode.isSaved ? nil : .now }
  }

  /// Marks episodes played or unplayed. A single episode marked from its menu also enters
  /// listening history; marking a whole show doesn't.
  func setPlayed(_ played: Bool, for episodes: [Episode], addingToHistory: Bool = false) throws {
    let now = Date.now
    try commit {
      // An episode that finished in one context is played but not yet done in the others.
      for episode in episodes
      where episode.isPlayed != played || episode.isMarkedPlayed != played {
        episode.setPlayed(played, at: now, addingToHistory: addingToHistory)
      }
    }
  }

  /// Hides an episode from history. Its listening progress is kept, and playing it again
  /// brings it back.
  func removeFromHistory(_ episode: Episode) throws {
    guard !episode.isHiddenFromHistory else { return }
    try commit { episode.isHiddenFromHistory = true }
  }

  // MARK: Playlists

  @discardableResult
  func createPlaylist(named name: String, containing episode: Episode? = nil) throws -> Playlist {
    let playlist = Playlist(
      name: try Self.validatedName(name), orders: preferences.values.playlistOrders)
    try commit {
      context.insert(playlist)
      if let episode { append(episode, to: playlist) }
    }
    return playlist
  }

  func renamePlaylist(_ playlist: Playlist, to name: String) throws {
    let name = try Self.validatedName(name)
    try commit { playlist.name = name }
  }

  func deletePlaylist(_ playlist: Playlist) throws {
    try commit { context.delete(playlist) }
  }

  func add(_ episode: Episode, to playlist: Playlist) throws {
    try commit { append(episode, to: playlist) }
  }

  func removeItems(_ items: [PlaylistItem], from playlist: Playlist) throws {
    try commit {
      for item in items where item.playlist === playlist { context.delete(item) }
    }
  }

  /// Moves items in Manual display order.
  func moveItems(in playlist: Playlist, fromOffsets offsets: IndexSet, toOffset destination: Int)
    throws
  {
    guard playlist.displayOrder == .manual else { throw LibraryError.manualDisplayRequired }
    var items = Self.ranked(playlist.items)
    items.move(fromOffsets: offsets, toOffset: destination)
    try commit {
      for (rank, item) in items.enumerated() where item.rank != rank { item.rank = rank }
    }
  }

  func setOrder(_ order: EpisodeOrder, field: EpisodeOrderField, for playlist: Playlist) throws {
    try commit {
      switch field {
      case .display: playlist.displayOrder = order
      case .playback: playlist.playbackOrder = order
      }
    }
  }

  /// Items whose episodes are still in the library, in the given order.
  func items(in playlist: Playlist, order: EpisodeOrder) -> [PlaylistItem] {
    let present = Self.ranked(playlist.items).filter { $0.episode != nil }
    return order.arrange(present, date: { $0.episode?.publishedAt }, identifier: \.id.uuidString)
  }

  private func append(_ episode: Episode, to playlist: Playlist) {
    let rank = (playlist.items.map(\.rank).max() ?? -1) + 1
    let item = PlaylistItem(episode: episode, rank: rank)
    context.insert(item)
    item.playlist = playlist
  }

  private static func ranked(_ items: [PlaylistItem]) -> [PlaylistItem] {
    items.sorted { ($0.rank, $0.id.uuidString) < ($1.rank, $1.id.uuidString) }
  }

  private static func validatedName(_ name: String) throws -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw LibraryError.emptyPlaylistName }
    return trimmed
  }

  private func commit(_ changes: () -> Void) throws {
    do {
      try context.commit(changes)
    } catch {
      throw LibraryError.couldNotSave
    }
  }
}

enum LibraryError: LocalizedError {
  case couldNotSave
  case emptyPlaylistName
  case manualDisplayRequired
  case invalidShowOrder

  var errorDescription: String? {
    switch self {
    case .couldNotSave: String(localized: "The library change couldn’t be saved. Try again.")
    case .emptyPlaylistName: String(localized: "Enter a name for the playlist.")
    case .manualDisplayRequired:
      String(localized: "Choose Manual display order before moving items.")
    case .invalidShowOrder: String(localized: "Choose a date order for podcast shows.")
    }
  }
}
