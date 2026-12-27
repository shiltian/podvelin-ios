import Foundation
import SwiftData

typealias Show = PodvelinSchemaV9.Show
typealias Episode = PodvelinSchemaV9.Episode
typealias Playlist = PodvelinSchemaV9.Playlist
typealias PlaylistItem = PodvelinSchemaV9.PlaylistItem
typealias PlaybackContextRecord = PodvelinSchemaV10.PlaybackContextRecord
typealias UpNextRecord = PodvelinSchemaV3.UpNextRecord
typealias Download = PodvelinSchemaV9.Download
typealias FeedAlias = PodvelinSchemaV1.FeedAlias

/// Every show, episode, playlist, listening position, and download lives in this one store.
/// Feed refreshes update the same records the library, player, and downloads use.
///
/// Each later version redeclares the models it changes and those that refer to them.
enum PodvelinSchemaV1: VersionedSchema {
  static let versionIdentifier = Schema.Version(1, 0, 0)

  static var models: [any PersistentModel.Type] {
    [
      Show.self, Episode.self, Playlist.self, PlaylistItem.self, PlaybackContextRecord.self,
      Download.self, FeedAlias.self,
    ]
  }

  @Model
  final class Show {
    #Index<Show>([\.followedAt], [\.lastOpenedAt])

    @Attribute(.unique) var id: String
    var title: String
    var author: String
    var summary: String
    var feedURL: URL
    var artworkURL: URL?
    var websiteURL: URL?
    var directoryID: Int?
    var isSerial: Bool

    /// Set while the show is followed.
    var followedAt: Date?
    /// Unfollowed shows stay cached for a while after they were last opened, or stored, as
    /// for an episode search's results.
    var lastOpenedAt: Date?

    var fetchedAt: Date?
    var etag: String?
    var lastModified: String?

    /// Per-show overrides. `nil` follows the app setting.
    var displayOrder: EpisodeOrder?
    var playbackOrder: EpisodeOrder?
    var automaticDownloads: AutomaticDownloadRule?
    var removesPlayedDownloads: Bool?
    var notifiesAfter: Date?
    var playbackRate: Double?
    var gain: Double?

    @Relationship(deleteRule: .cascade, inverse: \Episode.show)
    var episodes: [Episode] = []

    init(_ metadata: PodcastShow) {
      id = metadata.id
      title = metadata.title
      author = metadata.author
      summary = metadata.summary
      feedURL = metadata.feedURL
      artworkURL = metadata.artworkURL
      websiteURL = metadata.websiteURL
      directoryID = metadata.directoryID
      isSerial = metadata.isSerial
    }
  }

  @Model
  final class Episode {
    #Index<Episode>([\.publishedAt], [\.savedAt], [\.lastListenedAt])

    @Attribute(.unique) var id: String
    var show: Show?
    var title: String
    var summary: String
    /// Show notes as Markdown with links, when the publisher's notes contain links.
    var notes: String?
    var audioURL: URL
    var audioMediaType: String?
    var artworkURL: URL?
    var websiteURL: URL?
    var publishedAt: Date?
    var duration: TimeInterval?
    var isVideo: Bool
    var transcriptSources: [EpisodeTranscriptSource]
    var publisherIdentity: String?
    /// False once the publisher drops the episode from its feed. The record stays while
    /// the library, player, or downloads still refer to it.
    var isListedInFeed: Bool

    /// Set while the episode is saved.
    var savedAt: Date?
    /// The user removed an automatic download; automation leaves the episode alone.
    var skipsAutomaticDownload: Bool

    /// The latest listening position from any context.
    var progress: Double
    /// The duration measured by the player, which can differ from the feed's estimate.
    var measuredDuration: TimeInterval?
    var playedAt: Date?
    /// Distinguishes an explicit Mark as Played from finishing the episode.
    var isMarkedPlayed: Bool
    /// Set when the episode enters listening history.
    var lastListenedAt: Date?
    var isHiddenFromHistory: Bool

    @Relationship(deleteRule: .cascade, inverse: \Download.episode)
    var download: Download?

    @Relationship(deleteRule: .nullify, inverse: \PlaylistItem.episode)
    var playlistItems: [PlaylistItem] = []

    init(_ metadata: PodcastEpisode, show: Show?) {
      id = metadata.id
      self.show = show
      title = metadata.title
      summary = metadata.summary
      notes = metadata.notes
      audioURL = metadata.audioURL
      audioMediaType = metadata.audioMediaType
      artworkURL = metadata.artworkURL
      websiteURL = metadata.websiteURL
      publishedAt = metadata.publishedAt
      duration = metadata.duration
      isVideo = metadata.isVideo
      transcriptSources = metadata.transcriptSources
      publisherIdentity = metadata.publisherIdentity
      isListedInFeed = true
      skipsAutomaticDownload = false
      progress = 0
      isMarkedPlayed = false
      isHiddenFromHistory = false
    }
  }

  @Model
  final class Playlist {
    @Attribute(.unique) var id: UUID
    var name: String
    var createdAt: Date
    var displayOrder: EpisodeOrder
    var playbackOrder: EpisodeOrder

    @Relationship(deleteRule: .cascade, inverse: \PlaylistItem.playlist)
    var items: [PlaylistItem] = []

    init(id: UUID = UUID(), name: String, orders: EpisodeOrders, createdAt: Date = .now) {
      self.id = id
      self.name = name
      self.createdAt = createdAt
      displayOrder = orders.display
      playbackOrder = orders.playback
    }
  }

  /// One occurrence of an episode in a playlist. A playlist can hold the same episode twice.
  @Model
  final class PlaylistItem {
    @Attribute(.unique) var id: UUID
    var playlist: Playlist?
    var episode: Episode?
    var rank: Int

    init(id: UUID = UUID(), episode: Episode, rank: Int) {
      self.id = id
      self.episode = episode
      self.rank = rank
    }
  }

  /// The saved place, continuation, and Play Next items of one show, playlist, or episode.
  @Model
  final class PlaybackContextRecord {
    @Attribute(.unique) var key: String
    var state: ContextPlayback
    var isActive: Bool

    init(context: PlaybackContextID, state: ContextPlayback) {
      key = context.key
      self.state = state
      isActive = false
    }
  }

  /// A context's stored state as versions 1 and 2 keep it, with its own Play Next items.
  struct ContextPlayback: Codable, Equatable, Sendable {
    var current: PlaybackReference?
    var anchor: PlaybackReference
    var position: Double
    var updatedAt: Date
    var inserted: [PlaybackReference] = []
    var upcoming: [PlaybackReference]
    var omitted: Set<String> = []
  }

  @Model
  final class Download {
    enum Status: String, Codable, Sendable {
      case transferring, available, failed
    }

    @Attribute(.unique) var id: UUID
    var episode: Episode?
    /// The publisher's media URL when the transfer started.
    var sourceURL: URL
    var sourceDuration: TimeInterval?
    var requestedAt: Date
    var status: Status
    var failureReason: String?
    var isAutomatic: Bool
    var file: DownloadFile?

    init(episode: Episode, isAutomatic: Bool, requestedAt: Date = .now) {
      id = UUID()
      self.episode = episode
      sourceURL = episode.audioURL
      sourceDuration = episode.duration
      self.requestedAt = requestedAt
      status = .transferring
      self.isAutomatic = isAutomatic
    }
  }

  /// Maps the digest of a feed address, including redirects the publisher made permanent,
  /// to the show it belongs to.
  @Model
  final class FeedAlias {
    @Attribute(.unique) var digest: String
    var showID: String

    init(digest: String, showID: String) {
      self.digest = digest
      self.showID = showID
    }
  }
}

/// Contexts record their place while they play, apart from the state the queue shows.
enum PodvelinSchemaV2: VersionedSchema {
  static let versionIdentifier = Schema.Version(2, 0, 0)

  static var models: [any PersistentModel.Type] {
    [
      PodvelinSchemaV1.Show.self, PodvelinSchemaV1.Episode.self, PodvelinSchemaV1.Playlist.self,
      PodvelinSchemaV1.PlaylistItem.self, PlaybackContextRecord.self,
      PodvelinSchemaV1.Download.self, PodvelinSchemaV1.FeedAlias.self,
    ]
  }

  /// The saved place, continuation, and Play Next items of one show, playlist, or episode.
  @Model
  final class PlaybackContextRecord {
    @Attribute(.unique) var key: String
    var state: PodvelinSchemaV1.ContextPlayback
    var isActive: Bool
    /// The position recorded while the context plays. It's kept out of `state`, which
    /// everything showing the queue reads, so steady listening doesn't rewrite the queue.
    var checkpoint: PlaybackCheckpoint?

    init(context: PlaybackContextID, state: PodvelinSchemaV1.ContextPlayback) {
      key = context.key
      self.state = state
      isActive = false
    }
  }
}

/// One Up Next queue for every show, playlist, and episode, and the season, number, and
/// type a publisher gives each episode.
enum PodvelinSchemaV3: VersionedSchema {
  static let versionIdentifier = Schema.Version(3, 0, 0)

  static var models: [any PersistentModel.Type] {
    [
      Show.self, Episode.self, Playlist.self, PlaylistItem.self, PlaybackContextRecord.self,
      UpNextRecord.self, Download.self, PodvelinSchemaV1.FeedAlias.self,
    ]
  }

  @Model
  final class Show {
    #Index<Show>([\.followedAt], [\.lastOpenedAt])

    @Attribute(.unique) var id: String
    var title: String
    var author: String
    var summary: String
    var feedURL: URL
    var artworkURL: URL?
    var websiteURL: URL?
    var directoryID: Int?
    var isSerial: Bool

    /// Set while the show is followed.
    var followedAt: Date?
    /// Unfollowed shows stay cached for a while after they were last opened, or stored, as
    /// for an episode search's results.
    var lastOpenedAt: Date?

    var fetchedAt: Date?
    var etag: String?
    var lastModified: String?

    /// Per-show overrides. `nil` follows the app setting.
    var displayOrder: EpisodeOrder?
    var playbackOrder: EpisodeOrder?
    var automaticDownloads: AutomaticDownloadRule?
    var removesPlayedDownloads: Bool?
    var notifiesAfter: Date?
    var playbackRate: Double?
    var gain: Double?

    @Relationship(deleteRule: .cascade, inverse: \Episode.show)
    var episodes: [Episode] = []

    init(_ metadata: PodcastShow) {
      id = metadata.id
      title = metadata.title
      author = metadata.author
      summary = metadata.summary
      feedURL = metadata.feedURL
      artworkURL = metadata.artworkURL
      websiteURL = metadata.websiteURL
      directoryID = metadata.directoryID
      isSerial = metadata.isSerial
    }
  }

  @Model
  final class Episode {
    #Index<Episode>([\.publishedAt], [\.savedAt], [\.lastListenedAt])

    @Attribute(.unique) var id: String
    var show: Show?
    var title: String
    var summary: String
    /// Show notes as Markdown with links, when the publisher's notes contain links.
    var notes: String?
    var audioURL: URL
    var audioMediaType: String?
    /// The episode's own artwork, when the publisher gives it one apart from its show's.
    var artworkURL: URL?
    var websiteURL: URL?
    var publishedAt: Date?
    var duration: TimeInterval?
    var isVideo: Bool
    var transcriptSources: [EpisodeTranscriptSource]
    var publisherIdentity: String?
    /// The season, number, and type the publisher gives the episode.
    var season: Int?
    var episodeNumber: Int?
    var kind: EpisodeKind?
    /// False once the publisher drops the episode from its feed. The record stays while
    /// the library, player, or downloads still refer to it.
    var isListedInFeed: Bool

    /// Set while the episode is saved.
    var savedAt: Date?
    /// The user removed an automatic download; automation leaves the episode alone.
    var skipsAutomaticDownload: Bool

    /// The latest listening position from any context.
    var progress: Double
    /// The duration measured by the player, which can differ from the feed's estimate.
    var measuredDuration: TimeInterval?
    var playedAt: Date?
    /// Distinguishes an explicit Mark as Played from finishing the episode.
    var isMarkedPlayed: Bool
    /// Set when the episode enters listening history.
    var lastListenedAt: Date?
    var isHiddenFromHistory: Bool

    @Relationship(deleteRule: .cascade, inverse: \Download.episode)
    var download: Download?

    @Relationship(deleteRule: .nullify, inverse: \PlaylistItem.episode)
    var playlistItems: [PlaylistItem] = []

    init(_ metadata: PodcastEpisode, show: Show?) {
      id = metadata.id
      self.show = show
      title = metadata.title
      summary = metadata.summary
      notes = metadata.notes
      audioURL = metadata.audioURL
      audioMediaType = metadata.audioMediaType
      artworkURL = metadata.artworkURL
      websiteURL = metadata.websiteURL
      publishedAt = metadata.publishedAt
      duration = metadata.duration
      isVideo = metadata.isVideo
      transcriptSources = metadata.transcriptSources
      publisherIdentity = metadata.publisherIdentity
      season = metadata.season
      episodeNumber = metadata.episodeNumber
      kind = metadata.kind
      isListedInFeed = true
      skipsAutomaticDownload = false
      progress = 0
      isMarkedPlayed = false
      isHiddenFromHistory = false
    }
  }

  @Model
  final class Playlist {
    @Attribute(.unique) var id: UUID
    var name: String
    var createdAt: Date
    var displayOrder: EpisodeOrder
    var playbackOrder: EpisodeOrder

    @Relationship(deleteRule: .cascade, inverse: \PlaylistItem.playlist)
    var items: [PlaylistItem] = []

    init(id: UUID = UUID(), name: String, orders: EpisodeOrders, createdAt: Date = .now) {
      self.id = id
      self.name = name
      self.createdAt = createdAt
      displayOrder = orders.display
      playbackOrder = orders.playback
    }
  }

  /// One occurrence of an episode in a playlist. A playlist can hold the same episode twice.
  @Model
  final class PlaylistItem {
    @Attribute(.unique) var id: UUID
    var playlist: Playlist?
    var episode: Episode?
    var rank: Int

    init(id: UUID = UUID(), episode: Episode, rank: Int) {
      self.id = id
      self.episode = episode
      self.rank = rank
    }
  }

  /// The saved place and continuation of one show, playlist, or episode.
  @Model
  final class PlaybackContextRecord {
    @Attribute(.unique) var key: String
    var state: ContextPlayback
    var isActive: Bool
    /// The position recorded while the context played, before `PlaybackJournal` recorded it.
    var checkpoint: PlaybackCheckpoint?

    init(context: PlaybackContextID, state: ContextPlayback) {
      key = context.key
      self.state = state
      isActive = false
    }
  }

  /// Up Next: the episodes you chose to play next, in order. While they play, `following`
  /// keeps the show, playlist, or episode that continues after them.
  @Model
  final class UpNextRecord {
    @Attribute(.unique) var key: String
    var items: [PlaybackReference]
    /// The key of the context that continues once Up Next is done.
    var following: String?

    init(items: [PlaybackReference] = []) {
      key = "upNext"
      self.items = items
    }
  }

  @Model
  final class Download {
    enum Status: String, Codable, Sendable {
      case transferring, available, failed
    }

    @Attribute(.unique) var id: UUID
    var episode: Episode?
    /// The publisher's media URL when the transfer started.
    var sourceURL: URL
    var sourceDuration: TimeInterval?
    var requestedAt: Date
    var status: Status
    var failureReason: String?
    var isAutomatic: Bool
    var file: DownloadFile?

    init(episode: Episode, isAutomatic: Bool, requestedAt: Date = .now) {
      id = UUID()
      self.episode = episode
      sourceURL = episode.audioURL
      sourceDuration = episode.duration
      self.requestedAt = requestedAt
      status = .transferring
      self.isAutomatic = isAutomatic
    }
  }
}

/// A show's listed episodes are indexed in the order they're listed in.
enum PodvelinSchemaV4: VersionedSchema {
  static let versionIdentifier = Schema.Version(4, 0, 0)

  static var models: [any PersistentModel.Type] {
    [
      Show.self, Episode.self, Playlist.self, PlaylistItem.self,
      PodvelinSchemaV3.PlaybackContextRecord.self, PodvelinSchemaV3.UpNextRecord.self,
      Download.self, PodvelinSchemaV1.FeedAlias.self,
    ]
  }

  @Model
  final class Show {
    #Index<Show>([\.followedAt], [\.lastOpenedAt])

    @Attribute(.unique) var id: String
    var title: String
    var author: String
    var summary: String
    var feedURL: URL
    var artworkURL: URL?
    var websiteURL: URL?
    var directoryID: Int?
    var isSerial: Bool

    /// Set while the show is followed.
    var followedAt: Date?
    /// Unfollowed shows stay cached for a while after they were last opened, or stored, as
    /// for an episode search's results.
    var lastOpenedAt: Date?

    var fetchedAt: Date?
    var etag: String?
    var lastModified: String?

    /// Per-show overrides. `nil` follows the app setting.
    var displayOrder: EpisodeOrder?
    var playbackOrder: EpisodeOrder?
    var automaticDownloads: AutomaticDownloadRule?
    var removesPlayedDownloads: Bool?
    var notifiesAfter: Date?
    var playbackRate: Double?
    var gain: Double?

    @Relationship(deleteRule: .cascade, inverse: \Episode.show)
    var episodes: [Episode] = []

    init(_ metadata: PodcastShow) {
      id = metadata.id
      title = metadata.title
      author = metadata.author
      summary = metadata.summary
      feedURL = metadata.feedURL
      artworkURL = metadata.artworkURL
      websiteURL = metadata.websiteURL
      directoryID = metadata.directoryID
      isSerial = metadata.isSerial
    }
  }

  @Model
  final class Episode {
    /// The last index holds a show's listed episodes in the order they're listed in, so a
    /// show's newest episodes and its counts are read from the index rather than from every
    /// episode's row.
    #Index<Episode>(
      [\.publishedAt], [\.savedAt], [\.lastListenedAt],
      [\.show, \.isListedInFeed, \.publishedAt, \.season, \.episodeNumber, \.id])

    @Attribute(.unique) var id: String
    /// Marked as changed, because indexes aren't part of a model's version: without the
    /// mark, a store saved before the show index opens without building it.
    @Relationship(hashModifier: "showListing") var show: Show?
    var title: String
    var summary: String
    /// Show notes as Markdown with links, when the publisher's notes contain links.
    var notes: String?
    var audioURL: URL
    var audioMediaType: String?
    /// The episode's own artwork, when the publisher gives it one apart from its show's.
    var artworkURL: URL?
    var websiteURL: URL?
    var publishedAt: Date?
    var duration: TimeInterval?
    var isVideo: Bool
    var transcriptSources: [EpisodeTranscriptSource]
    var publisherIdentity: String?
    /// The season, number, and type the publisher gives the episode.
    var season: Int?
    var episodeNumber: Int?
    var kind: EpisodeKind?
    /// False once the publisher drops the episode from its feed. The record stays while
    /// the library, player, or downloads still refer to it.
    var isListedInFeed: Bool

    /// Set while the episode is saved.
    var savedAt: Date?
    /// The user removed an automatic download; automation leaves the episode alone.
    var skipsAutomaticDownload: Bool

    /// The latest listening position from any context.
    var progress: Double
    /// The duration measured by the player, which can differ from the feed's estimate.
    var measuredDuration: TimeInterval?
    var playedAt: Date?
    /// Distinguishes an explicit Mark as Played from finishing the episode.
    var isMarkedPlayed: Bool
    /// Set when the episode enters listening history.
    var lastListenedAt: Date?
    var isHiddenFromHistory: Bool

    @Relationship(deleteRule: .cascade, inverse: \Download.episode)
    var download: Download?

    @Relationship(deleteRule: .nullify, inverse: \PlaylistItem.episode)
    var playlistItems: [PlaylistItem] = []

    init(_ metadata: PodcastEpisode, show: Show?) {
      id = metadata.id
      self.show = show
      title = metadata.title
      summary = metadata.summary
      notes = metadata.notes
      audioURL = metadata.audioURL
      audioMediaType = metadata.audioMediaType
      artworkURL = metadata.artworkURL
      websiteURL = metadata.websiteURL
      publishedAt = metadata.publishedAt
      duration = metadata.duration
      isVideo = metadata.isVideo
      transcriptSources = metadata.transcriptSources
      publisherIdentity = metadata.publisherIdentity
      season = metadata.season
      episodeNumber = metadata.episodeNumber
      kind = metadata.kind
      isListedInFeed = true
      skipsAutomaticDownload = false
      progress = 0
      isMarkedPlayed = false
      isHiddenFromHistory = false
    }
  }

  @Model
  final class Playlist {
    @Attribute(.unique) var id: UUID
    var name: String
    var createdAt: Date
    var displayOrder: EpisodeOrder
    var playbackOrder: EpisodeOrder

    @Relationship(deleteRule: .cascade, inverse: \PlaylistItem.playlist)
    var items: [PlaylistItem] = []

    init(id: UUID = UUID(), name: String, orders: EpisodeOrders, createdAt: Date = .now) {
      self.id = id
      self.name = name
      self.createdAt = createdAt
      displayOrder = orders.display
      playbackOrder = orders.playback
    }
  }

  @Model
  final class PlaylistItem {
    @Attribute(.unique) var id: UUID
    var playlist: Playlist?
    var episode: Episode?
    var rank: Int

    init(id: UUID = UUID(), episode: Episode, rank: Int) {
      self.id = id
      self.episode = episode
      self.rank = rank
    }
  }

  @Model
  final class Download {
    enum Status: String, Codable, Sendable {
      case transferring, available, failed
    }

    @Attribute(.unique) var id: UUID
    var episode: Episode?
    /// The publisher's media URL when the transfer started.
    var sourceURL: URL
    var sourceDuration: TimeInterval?
    var requestedAt: Date
    var status: Status
    var failureReason: String?
    var isAutomatic: Bool
    var file: DownloadFile?

    init(episode: Episode, isAutomatic: Bool, requestedAt: Date = .now) {
      id = UUID()
      self.episode = episode
      sourceURL = episode.audioURL
      sourceDuration = episode.duration
      self.requestedAt = requestedAt
      status = .transferring
      self.isAutomatic = isAutomatic
    }
  }
}

/// Shows keep the language their feeds give, and whether their episodes are transcribed as they
/// play.
enum PodvelinSchemaV5: VersionedSchema {
  static let versionIdentifier = Schema.Version(5, 0, 0)

  static var models: [any PersistentModel.Type] {
    [
      Show.self, Episode.self, Playlist.self, PlaylistItem.self,
      PodvelinSchemaV3.PlaybackContextRecord.self, PodvelinSchemaV3.UpNextRecord.self,
      Download.self, PodvelinSchemaV1.FeedAlias.self,
    ]
  }

  @Model
  final class Show {
    #Index<Show>([\.followedAt], [\.lastOpenedAt])

    @Attribute(.unique) var id: String
    var title: String
    var author: String
    var summary: String
    var feedURL: URL
    var artworkURL: URL?
    var websiteURL: URL?
    var directoryID: Int?
    var isSerial: Bool
    /// The language the publisher says the show is in, such as `en-us`.
    var language: String?

    /// Set while the show is followed.
    var followedAt: Date?
    /// Unfollowed shows stay cached for a while after they were last opened, or stored, as
    /// for an episode search's results.
    var lastOpenedAt: Date?

    var fetchedAt: Date?
    var etag: String?
    var lastModified: String?

    /// Per-show overrides. `nil` follows the app setting.
    var displayOrder: EpisodeOrder?
    var playbackOrder: EpisodeOrder?
    var automaticDownloads: AutomaticDownloadRule?
    var removesPlayedDownloads: Bool?
    var notifiesAfter: Date?
    var playbackRate: Double?
    var gain: Double?
    var transcribesAutomatically: Bool?

    @Relationship(deleteRule: .cascade, inverse: \Episode.show)
    var episodes: [Episode] = []

    init(_ metadata: PodcastShow) {
      id = metadata.id
      title = metadata.title
      author = metadata.author
      summary = metadata.summary
      feedURL = metadata.feedURL
      artworkURL = metadata.artworkURL
      websiteURL = metadata.websiteURL
      directoryID = metadata.directoryID
      isSerial = metadata.isSerial
      language = metadata.language
    }
  }

  @Model
  final class Episode {
    /// The last index holds a show's listed episodes in the order they're listed in, so a
    /// show's newest episodes and its counts are read from the index rather than from every
    /// episode's row.
    #Index<Episode>(
      [\.publishedAt], [\.savedAt], [\.lastListenedAt],
      [\.show, \.isListedInFeed, \.publishedAt, \.season, \.episodeNumber, \.id])

    @Attribute(.unique) var id: String
    /// Marked as changed, because indexes aren't part of a model's version: without the
    /// mark, a store saved before the show index opens without building it.
    @Relationship(hashModifier: "showListing") var show: Show?
    var title: String
    var summary: String
    /// Show notes as Markdown with links, when the publisher's notes contain links.
    var notes: String?
    var audioURL: URL
    var audioMediaType: String?
    /// The episode's own artwork, when the publisher gives it one apart from its show's.
    var artworkURL: URL?
    var websiteURL: URL?
    var publishedAt: Date?
    var duration: TimeInterval?
    var isVideo: Bool
    var transcriptSources: [EpisodeTranscriptSource]
    var publisherIdentity: String?
    /// The season, number, and type the publisher gives the episode.
    var season: Int?
    var episodeNumber: Int?
    var kind: EpisodeKind?
    /// False once the publisher drops the episode from its feed. The record stays while
    /// the library, player, or downloads still refer to it.
    var isListedInFeed: Bool

    /// Set while the episode is saved.
    var savedAt: Date?
    /// The user removed an automatic download; automation leaves the episode alone.
    var skipsAutomaticDownload: Bool

    /// The latest listening position from any context.
    var progress: Double
    /// The duration measured by the player, which can differ from the feed's estimate.
    var measuredDuration: TimeInterval?
    var playedAt: Date?
    /// Distinguishes an explicit Mark as Played from finishing the episode.
    var isMarkedPlayed: Bool
    /// Set when the episode enters listening history.
    var lastListenedAt: Date?
    var isHiddenFromHistory: Bool

    @Relationship(deleteRule: .cascade, inverse: \Download.episode)
    var download: Download?

    @Relationship(deleteRule: .nullify, inverse: \PlaylistItem.episode)
    var playlistItems: [PlaylistItem] = []

    init(_ metadata: PodcastEpisode, show: Show?) {
      id = metadata.id
      self.show = show
      title = metadata.title
      summary = metadata.summary
      notes = metadata.notes
      audioURL = metadata.audioURL
      audioMediaType = metadata.audioMediaType
      artworkURL = metadata.artworkURL
      websiteURL = metadata.websiteURL
      publishedAt = metadata.publishedAt
      duration = metadata.duration
      isVideo = metadata.isVideo
      transcriptSources = metadata.transcriptSources
      publisherIdentity = metadata.publisherIdentity
      season = metadata.season
      episodeNumber = metadata.episodeNumber
      kind = metadata.kind
      isListedInFeed = true
      skipsAutomaticDownload = false
      progress = 0
      isMarkedPlayed = false
      isHiddenFromHistory = false
    }
  }

  @Model
  final class Playlist {
    @Attribute(.unique) var id: UUID
    var name: String
    var createdAt: Date
    var displayOrder: EpisodeOrder
    var playbackOrder: EpisodeOrder

    @Relationship(deleteRule: .cascade, inverse: \PlaylistItem.playlist)
    var items: [PlaylistItem] = []

    init(id: UUID = UUID(), name: String, orders: EpisodeOrders, createdAt: Date = .now) {
      self.id = id
      self.name = name
      self.createdAt = createdAt
      displayOrder = orders.display
      playbackOrder = orders.playback
    }
  }

  @Model
  final class PlaylistItem {
    @Attribute(.unique) var id: UUID
    var playlist: Playlist?
    var episode: Episode?
    var rank: Int

    init(id: UUID = UUID(), episode: Episode, rank: Int) {
      self.id = id
      self.episode = episode
      self.rank = rank
    }
  }

  @Model
  final class Download {
    enum Status: String, Codable, Sendable {
      case transferring, available, failed
    }

    @Attribute(.unique) var id: UUID
    var episode: Episode?
    /// The publisher's media URL when the transfer started.
    var sourceURL: URL
    var sourceDuration: TimeInterval?
    var requestedAt: Date
    var status: Status
    var failureReason: String?
    var isAutomatic: Bool
    var file: DownloadFile?

    init(episode: Episode, isAutomatic: Bool, requestedAt: Date = .now) {
      id = UUID()
      self.episode = episode
      sourceURL = episode.audioURL
      sourceDuration = episode.duration
      self.requestedAt = requestedAt
      status = .transferring
      self.isAutomatic = isAutomatic
    }
  }
}

/// Episodes refer to their shows, but shows no longer to their episodes. While they did, adding
/// an episode took longer the more its show had, and adding one off the main thread wrote back
/// the whole show, undoing a follow made meanwhile.
enum PodvelinSchemaV6: VersionedSchema {
  static let versionIdentifier = Schema.Version(6, 0, 0)

  static var models: [any PersistentModel.Type] {
    [
      Show.self, Episode.self, Playlist.self, PlaylistItem.self,
      PodvelinSchemaV3.PlaybackContextRecord.self, PodvelinSchemaV3.UpNextRecord.self,
      Download.self, PodvelinSchemaV1.FeedAlias.self,
    ]
  }

  @Model
  final class Show {
    #Index<Show>([\.followedAt], [\.lastOpenedAt])

    @Attribute(.unique) var id: String
    var title: String
    var author: String
    var summary: String
    var feedURL: URL
    var artworkURL: URL?
    var websiteURL: URL?
    var directoryID: Int?
    var isSerial: Bool
    /// The language the publisher says the show is in, such as `en-us`.
    var language: String?

    /// Set while the show is followed.
    var followedAt: Date?
    /// Unfollowed shows stay cached for a while after they were last opened, or stored, as
    /// for an episode search's results.
    var lastOpenedAt: Date?

    var fetchedAt: Date?
    var etag: String?
    var lastModified: String?

    /// Per-show overrides. `nil` follows the app setting.
    var displayOrder: EpisodeOrder?
    var playbackOrder: EpisodeOrder?
    var automaticDownloads: AutomaticDownloadRule?
    var removesPlayedDownloads: Bool?
    var notifiesAfter: Date?
    var playbackRate: Double?
    var gain: Double?
    var transcribesAutomatically: Bool?

    init(_ metadata: PodcastShow) {
      id = metadata.id
      title = metadata.title
      author = metadata.author
      summary = metadata.summary
      feedURL = metadata.feedURL
      artworkURL = metadata.artworkURL
      websiteURL = metadata.websiteURL
      directoryID = metadata.directoryID
      isSerial = metadata.isSerial
      language = metadata.language
    }
  }

  @Model
  final class Episode {
    /// The last index holds a show's listed episodes in the order they're listed in, so a
    /// show's newest episodes and its counts are read from the index rather than from every
    /// episode's row.
    #Index<Episode>(
      [\.publishedAt], [\.savedAt], [\.lastListenedAt],
      [\.show, \.isListedInFeed, \.publishedAt, \.season, \.episodeNumber, \.id])

    @Attribute(.unique) var id: String
    /// Marked as changed, because indexes aren't part of a model's version: without the
    /// mark, a store saved before the show index opens without building it.
    @Relationship(hashModifier: "showListing") var show: Show?
    var title: String
    var summary: String
    /// Show notes as Markdown with links, when the publisher's notes contain links.
    var notes: String?
    var audioURL: URL
    var audioMediaType: String?
    /// The episode's own artwork, when the publisher gives it one apart from its show's.
    var artworkURL: URL?
    var websiteURL: URL?
    var publishedAt: Date?
    var duration: TimeInterval?
    var isVideo: Bool
    var transcriptSources: [EpisodeTranscriptSource]
    var publisherIdentity: String?
    /// The season, number, and type the publisher gives the episode.
    var season: Int?
    var episodeNumber: Int?
    var kind: EpisodeKind?
    /// False once the publisher drops the episode from its feed. The record stays while
    /// the library, player, or downloads still refer to it.
    var isListedInFeed: Bool

    /// Set while the episode is saved.
    var savedAt: Date?
    /// The user removed an automatic download; automation leaves the episode alone.
    var skipsAutomaticDownload: Bool

    /// The latest listening position from any context.
    var progress: Double
    /// The duration measured by the player, which can differ from the feed's estimate.
    var measuredDuration: TimeInterval?
    var playedAt: Date?
    /// Distinguishes an explicit Mark as Played from finishing the episode.
    var isMarkedPlayed: Bool
    /// Set when the episode enters listening history.
    var lastListenedAt: Date?
    var isHiddenFromHistory: Bool

    @Relationship(deleteRule: .cascade, inverse: \Download.episode)
    var download: Download?

    @Relationship(deleteRule: .nullify, inverse: \PlaylistItem.episode)
    var playlistItems: [PlaylistItem] = []

    init(_ metadata: PodcastEpisode, show: Show?) {
      id = metadata.id
      self.show = show
      title = metadata.title
      summary = metadata.summary
      notes = metadata.notes
      audioURL = metadata.audioURL
      audioMediaType = metadata.audioMediaType
      artworkURL = metadata.artworkURL
      websiteURL = metadata.websiteURL
      publishedAt = metadata.publishedAt
      duration = metadata.duration
      isVideo = metadata.isVideo
      transcriptSources = metadata.transcriptSources
      publisherIdentity = metadata.publisherIdentity
      season = metadata.season
      episodeNumber = metadata.episodeNumber
      kind = metadata.kind
      isListedInFeed = true
      skipsAutomaticDownload = false
      progress = 0
      isMarkedPlayed = false
      isHiddenFromHistory = false
    }
  }

  @Model
  final class Playlist {
    @Attribute(.unique) var id: UUID
    var name: String
    var createdAt: Date
    var displayOrder: EpisodeOrder
    var playbackOrder: EpisodeOrder

    @Relationship(deleteRule: .cascade, inverse: \PlaylistItem.playlist)
    var items: [PlaylistItem] = []

    init(id: UUID = UUID(), name: String, orders: EpisodeOrders, createdAt: Date = .now) {
      self.id = id
      self.name = name
      self.createdAt = createdAt
      displayOrder = orders.display
      playbackOrder = orders.playback
    }
  }

  @Model
  final class PlaylistItem {
    @Attribute(.unique) var id: UUID
    var playlist: Playlist?
    var episode: Episode?
    var rank: Int

    init(id: UUID = UUID(), episode: Episode, rank: Int) {
      self.id = id
      self.episode = episode
      self.rank = rank
    }
  }

  @Model
  final class Download {
    enum Status: String, Codable, Sendable {
      case transferring, available, failed
    }

    @Attribute(.unique) var id: UUID
    var episode: Episode?
    /// The publisher's media URL when the transfer started.
    var sourceURL: URL
    var sourceDuration: TimeInterval?
    var requestedAt: Date
    var status: Status
    var failureReason: String?
    var isAutomatic: Bool
    var file: DownloadFile?

    init(episode: Episode, isAutomatic: Bool, requestedAt: Date = .now) {
      id = UUID()
      self.episode = episode
      sourceURL = episode.audioURL
      sourceDuration = episode.duration
      self.requestedAt = requestedAt
      status = .transferring
      self.isAutomatic = isAutomatic
    }
  }
}

/// Shows remember which of their episodes their pages list.
enum PodvelinSchemaV7: VersionedSchema {
  static let versionIdentifier = Schema.Version(7, 0, 0)

  static var models: [any PersistentModel.Type] {
    [
      Show.self, Episode.self, Playlist.self, PlaylistItem.self,
      PodvelinSchemaV3.PlaybackContextRecord.self, PodvelinSchemaV3.UpNextRecord.self,
      Download.self, PodvelinSchemaV1.FeedAlias.self,
    ]
  }

  @Model
  final class Show {
    #Index<Show>([\.followedAt], [\.lastOpenedAt])

    @Attribute(.unique) var id: String
    var title: String
    var author: String
    var summary: String
    var feedURL: URL
    var artworkURL: URL?
    var websiteURL: URL?
    var directoryID: Int?
    var isSerial: Bool
    /// The language the publisher says the show is in, such as `en-us`.
    var language: String?

    /// Set while the show is followed.
    var followedAt: Date?
    /// Unfollowed shows stay cached for a while after they were last opened, or stored, as
    /// for an episode search's results.
    var lastOpenedAt: Date?

    var fetchedAt: Date?
    var etag: String?
    var lastModified: String?

    /// Per-show overrides. `nil` follows the app setting.
    var displayOrder: EpisodeOrder?
    var playbackOrder: EpisodeOrder?
    var automaticDownloads: AutomaticDownloadRule?
    var removesPlayedDownloads: Bool?
    var notifiesAfter: Date?
    var playbackRate: Double?
    var gain: Double?
    var transcribesAutomatically: Bool?
    /// Which of its episodes the show's page lists. `nil` lists them all.
    var episodeFilter: EpisodeFilter?

    init(_ metadata: PodcastShow) {
      id = metadata.id
      title = metadata.title
      author = metadata.author
      summary = metadata.summary
      feedURL = metadata.feedURL
      artworkURL = metadata.artworkURL
      websiteURL = metadata.websiteURL
      directoryID = metadata.directoryID
      isSerial = metadata.isSerial
      language = metadata.language
    }
  }

  @Model
  final class Episode {
    /// The last index holds a show's listed episodes in the order they're listed in, so a
    /// show's newest episodes and its counts are read from the index rather than from every
    /// episode's row.
    #Index<Episode>(
      [\.publishedAt], [\.savedAt], [\.lastListenedAt],
      [\.show, \.isListedInFeed, \.publishedAt, \.season, \.episodeNumber, \.id])

    @Attribute(.unique) var id: String
    /// Marked as changed, because indexes aren't part of a model's version: without the
    /// mark, a store saved before the show index opens without building it.
    @Relationship(hashModifier: "showListing") var show: Show?
    var title: String
    var summary: String
    /// Show notes as Markdown with links, when the publisher's notes contain links.
    var notes: String?
    var audioURL: URL
    var audioMediaType: String?
    /// The episode's own artwork, when the publisher gives it one apart from its show's.
    var artworkURL: URL?
    var websiteURL: URL?
    var publishedAt: Date?
    var duration: TimeInterval?
    var isVideo: Bool
    var transcriptSources: [EpisodeTranscriptSource]
    var publisherIdentity: String?
    /// The season, number, and type the publisher gives the episode.
    var season: Int?
    var episodeNumber: Int?
    var kind: EpisodeKind?
    /// False once the publisher drops the episode from its feed. The record stays while
    /// the library, player, or downloads still refer to it.
    var isListedInFeed: Bool

    /// Set while the episode is saved.
    var savedAt: Date?
    /// The user removed an automatic download; automation leaves the episode alone.
    var skipsAutomaticDownload: Bool

    /// The latest listening position from any context.
    var progress: Double
    /// The duration measured by the player, which can differ from the feed's estimate.
    var measuredDuration: TimeInterval?
    var playedAt: Date?
    /// Distinguishes an explicit Mark as Played from finishing the episode.
    var isMarkedPlayed: Bool
    /// Set when the episode enters listening history.
    var lastListenedAt: Date?
    var isHiddenFromHistory: Bool

    @Relationship(deleteRule: .cascade, inverse: \Download.episode)
    var download: Download?

    @Relationship(deleteRule: .nullify, inverse: \PlaylistItem.episode)
    var playlistItems: [PlaylistItem] = []

    init(_ metadata: PodcastEpisode, show: Show?) {
      id = metadata.id
      self.show = show
      title = metadata.title
      summary = metadata.summary
      notes = metadata.notes
      audioURL = metadata.audioURL
      audioMediaType = metadata.audioMediaType
      artworkURL = metadata.artworkURL
      websiteURL = metadata.websiteURL
      publishedAt = metadata.publishedAt
      duration = metadata.duration
      isVideo = metadata.isVideo
      transcriptSources = metadata.transcriptSources
      publisherIdentity = metadata.publisherIdentity
      season = metadata.season
      episodeNumber = metadata.episodeNumber
      kind = metadata.kind
      isListedInFeed = true
      skipsAutomaticDownload = false
      progress = 0
      isMarkedPlayed = false
      isHiddenFromHistory = false
    }
  }

  @Model
  final class Playlist {
    @Attribute(.unique) var id: UUID
    var name: String
    var createdAt: Date
    var displayOrder: EpisodeOrder
    var playbackOrder: EpisodeOrder

    @Relationship(deleteRule: .cascade, inverse: \PlaylistItem.playlist)
    var items: [PlaylistItem] = []

    init(id: UUID = UUID(), name: String, orders: EpisodeOrders, createdAt: Date = .now) {
      self.id = id
      self.name = name
      self.createdAt = createdAt
      displayOrder = orders.display
      playbackOrder = orders.playback
    }
  }

  @Model
  final class PlaylistItem {
    @Attribute(.unique) var id: UUID
    var playlist: Playlist?
    var episode: Episode?
    var rank: Int

    init(id: UUID = UUID(), episode: Episode, rank: Int) {
      self.id = id
      self.episode = episode
      self.rank = rank
    }
  }

  @Model
  final class Download {
    enum Status: String, Codable, Sendable {
      case transferring, available, failed
    }

    @Attribute(.unique) var id: UUID
    var episode: Episode?
    /// The publisher's media URL when the transfer started.
    var sourceURL: URL
    var sourceDuration: TimeInterval?
    var requestedAt: Date
    var status: Status
    var failureReason: String?
    var isAutomatic: Bool
    var file: DownloadFile?

    init(episode: Episode, isAutomatic: Bool, requestedAt: Date = .now) {
      id = UUID()
      self.episode = episode
      sourceURL = episode.audioURL
      sourceDuration = episode.duration
      self.requestedAt = requestedAt
      status = .transferring
      self.isAutomatic = isAutomatic
    }
  }
}

/// A show without a filter of its own lists a followed show's unplayed episodes, so a filter of
/// All Episodes is stored as such.
enum PodvelinSchemaV8: VersionedSchema {
  static let versionIdentifier = Schema.Version(8, 0, 0)

  static var models: [any PersistentModel.Type] {
    [
      Show.self, Episode.self, Playlist.self, PlaylistItem.self,
      PodvelinSchemaV3.PlaybackContextRecord.self, PodvelinSchemaV3.UpNextRecord.self,
      Download.self, PodvelinSchemaV1.FeedAlias.self,
    ]
  }

  @Model
  final class Show {
    #Index<Show>([\.followedAt], [\.lastOpenedAt])

    @Attribute(.unique) var id: String
    var title: String
    var author: String
    var summary: String
    var feedURL: URL
    var artworkURL: URL?
    var websiteURL: URL?
    var directoryID: Int?
    var isSerial: Bool
    /// The language the publisher says the show is in, such as `en-us`.
    var language: String?

    /// Set while the show is followed.
    var followedAt: Date?
    /// Unfollowed shows stay cached for a while after they were last opened, or stored, as
    /// for an episode search's results.
    var lastOpenedAt: Date?

    var fetchedAt: Date?
    var etag: String?
    var lastModified: String?

    /// Per-show overrides. `nil` follows the app setting.
    var displayOrder: EpisodeOrder?
    var playbackOrder: EpisodeOrder?
    var automaticDownloads: AutomaticDownloadRule?
    var removesPlayedDownloads: Bool?
    var notifiesAfter: Date?
    var playbackRate: Double?
    var gain: Double?
    var transcribesAutomatically: Bool?
    /// The filter you chose for the show's page. `nil`, when you haven't, lists a followed
    /// show's unplayed episodes and other shows' every one. The previous version's
    /// `episodeFilter` stored All Episodes as `nil` too.
    @Attribute(originalName: "episodeFilter") var chosenEpisodeFilter: EpisodeFilter?

    init(_ metadata: PodcastShow) {
      id = metadata.id
      title = metadata.title
      author = metadata.author
      summary = metadata.summary
      feedURL = metadata.feedURL
      artworkURL = metadata.artworkURL
      websiteURL = metadata.websiteURL
      directoryID = metadata.directoryID
      isSerial = metadata.isSerial
      language = metadata.language
    }
  }

  @Model
  final class Episode {
    /// The last index holds a show's listed episodes in the order they're listed in, so a
    /// show's newest episodes and its counts are read from the index rather than from every
    /// episode's row.
    #Index<Episode>(
      [\.publishedAt], [\.savedAt], [\.lastListenedAt],
      [\.show, \.isListedInFeed, \.publishedAt, \.season, \.episodeNumber, \.id])

    @Attribute(.unique) var id: String
    /// Marked as changed, because indexes aren't part of a model's version: without the
    /// mark, a store saved before the show index opens without building it.
    @Relationship(hashModifier: "showListing") var show: Show?
    var title: String
    var summary: String
    /// Show notes as Markdown with links, when the publisher's notes contain links.
    var notes: String?
    var audioURL: URL
    var audioMediaType: String?
    /// The episode's own artwork, when the publisher gives it one apart from its show's.
    var artworkURL: URL?
    var websiteURL: URL?
    var publishedAt: Date?
    var duration: TimeInterval?
    var isVideo: Bool
    var transcriptSources: [EpisodeTranscriptSource]
    var publisherIdentity: String?
    /// The season, number, and type the publisher gives the episode.
    var season: Int?
    var episodeNumber: Int?
    var kind: EpisodeKind?
    /// False once the publisher drops the episode from its feed. The record stays while
    /// the library, player, or downloads still refer to it.
    var isListedInFeed: Bool

    /// Set while the episode is saved.
    var savedAt: Date?
    /// The user removed an automatic download; automation leaves the episode alone.
    var skipsAutomaticDownload: Bool

    /// The latest listening position from any context.
    var progress: Double
    /// The duration measured by the player, which can differ from the feed's estimate.
    var measuredDuration: TimeInterval?
    var playedAt: Date?
    /// Distinguishes an explicit Mark as Played from finishing the episode.
    var isMarkedPlayed: Bool
    /// Set when the episode enters listening history.
    var lastListenedAt: Date?
    var isHiddenFromHistory: Bool

    @Relationship(deleteRule: .cascade, inverse: \Download.episode)
    var download: Download?

    @Relationship(deleteRule: .nullify, inverse: \PlaylistItem.episode)
    var playlistItems: [PlaylistItem] = []

    init(_ metadata: PodcastEpisode, show: Show?) {
      id = metadata.id
      self.show = show
      title = metadata.title
      summary = metadata.summary
      notes = metadata.notes
      audioURL = metadata.audioURL
      audioMediaType = metadata.audioMediaType
      artworkURL = metadata.artworkURL
      websiteURL = metadata.websiteURL
      publishedAt = metadata.publishedAt
      duration = metadata.duration
      isVideo = metadata.isVideo
      transcriptSources = metadata.transcriptSources
      publisherIdentity = metadata.publisherIdentity
      season = metadata.season
      episodeNumber = metadata.episodeNumber
      kind = metadata.kind
      isListedInFeed = true
      skipsAutomaticDownload = false
      progress = 0
      isMarkedPlayed = false
      isHiddenFromHistory = false
    }
  }

  @Model
  final class Playlist {
    @Attribute(.unique) var id: UUID
    var name: String
    var createdAt: Date
    var displayOrder: EpisodeOrder
    var playbackOrder: EpisodeOrder

    @Relationship(deleteRule: .cascade, inverse: \PlaylistItem.playlist)
    var items: [PlaylistItem] = []

    init(id: UUID = UUID(), name: String, orders: EpisodeOrders, createdAt: Date = .now) {
      self.id = id
      self.name = name
      self.createdAt = createdAt
      displayOrder = orders.display
      playbackOrder = orders.playback
    }
  }

  @Model
  final class PlaylistItem {
    @Attribute(.unique) var id: UUID
    var playlist: Playlist?
    var episode: Episode?
    var rank: Int

    init(id: UUID = UUID(), episode: Episode, rank: Int) {
      self.id = id
      self.episode = episode
      self.rank = rank
    }
  }

  @Model
  final class Download {
    enum Status: String, Codable, Sendable {
      case transferring, available, failed
    }

    @Attribute(.unique) var id: UUID
    var episode: Episode?
    /// The publisher's media URL when the transfer started.
    var sourceURL: URL
    var sourceDuration: TimeInterval?
    var requestedAt: Date
    var status: Status
    var failureReason: String?
    var isAutomatic: Bool
    var file: DownloadFile?

    init(episode: Episode, isAutomatic: Bool, requestedAt: Date = .now) {
      id = UUID()
      self.episode = episode
      sourceURL = episode.audioURL
      sourceDuration = episode.duration
      self.requestedAt = requestedAt
      status = .transferring
      self.isAutomatic = isAutomatic
    }
  }
}

/// Episodes remember that you removed them from Continue Playing, which keeps their position.
enum PodvelinSchemaV9: VersionedSchema {
  static let versionIdentifier = Schema.Version(9, 0, 0)

  static var models: [any PersistentModel.Type] {
    [
      Show.self, Episode.self, Playlist.self, PlaylistItem.self,
      PodvelinSchemaV3.PlaybackContextRecord.self, PodvelinSchemaV3.UpNextRecord.self,
      Download.self, PodvelinSchemaV1.FeedAlias.self,
    ]
  }

  @Model
  final class Show {
    #Index<Show>([\.followedAt], [\.lastOpenedAt])

    @Attribute(.unique) var id: String
    var title: String
    var author: String
    var summary: String
    var feedURL: URL
    var artworkURL: URL?
    var websiteURL: URL?
    var directoryID: Int?
    var isSerial: Bool
    /// The language the publisher says the show is in, such as `en-us`.
    var language: String?

    /// Set while the show is followed.
    var followedAt: Date?
    /// Unfollowed shows stay cached for a while after they were last opened, or stored, as
    /// for an episode search's results.
    var lastOpenedAt: Date?

    var fetchedAt: Date?
    var etag: String?
    var lastModified: String?

    /// Per-show overrides. `nil` follows the app setting.
    var displayOrder: EpisodeOrder?
    var playbackOrder: EpisodeOrder?
    var automaticDownloads: AutomaticDownloadRule?
    var removesPlayedDownloads: Bool?
    var notifiesAfter: Date?
    var playbackRate: Double?
    var gain: Double?
    var transcribesAutomatically: Bool?
    /// The filter you chose for the show's page. `nil`, when you haven't, lists a followed
    /// show's unplayed episodes and other shows' every one. It keeps
    /// the name it had before the previous version, which is what a migration matches it by.
    @Attribute(originalName: "episodeFilter") var chosenEpisodeFilter: EpisodeFilter?

    init(_ metadata: PodcastShow) {
      id = metadata.id
      title = metadata.title
      author = metadata.author
      summary = metadata.summary
      feedURL = metadata.feedURL
      artworkURL = metadata.artworkURL
      websiteURL = metadata.websiteURL
      directoryID = metadata.directoryID
      isSerial = metadata.isSerial
      language = metadata.language
    }
  }

  @Model
  final class Episode {
    /// The last index holds a show's listed episodes in the order they're listed in, so a
    /// show's newest episodes and its counts are read from the index rather than from every
    /// episode's row.
    #Index<Episode>(
      [\.publishedAt], [\.savedAt], [\.lastListenedAt],
      [\.show, \.isListedInFeed, \.publishedAt, \.season, \.episodeNumber, \.id])

    @Attribute(.unique) var id: String
    /// Marked as changed, because indexes aren't part of a model's version: without the
    /// mark, a store saved before the show index opens without building it.
    @Relationship(hashModifier: "showListing") var show: Show?
    var title: String
    var summary: String
    /// Show notes as Markdown with links, when the publisher's notes contain links.
    var notes: String?
    var audioURL: URL
    var audioMediaType: String?
    /// The episode's own artwork, when the publisher gives it one apart from its show's.
    var artworkURL: URL?
    var websiteURL: URL?
    var publishedAt: Date?
    var duration: TimeInterval?
    var isVideo: Bool
    var transcriptSources: [EpisodeTranscriptSource]
    var publisherIdentity: String?
    /// The season, number, and type the publisher gives the episode.
    var season: Int?
    var episodeNumber: Int?
    var kind: EpisodeKind?
    /// False once the publisher drops the episode from its feed. The record stays while
    /// the library, player, or downloads still refer to it.
    var isListedInFeed: Bool

    /// Set while the episode is saved.
    var savedAt: Date?
    /// The user removed an automatic download; automation leaves the episode alone.
    var skipsAutomaticDownload: Bool

    /// The latest listening position from any context.
    var progress: Double
    /// The duration measured by the player, which can differ from the feed's estimate.
    var measuredDuration: TimeInterval?
    var playedAt: Date?
    /// Distinguishes an explicit Mark as Played from finishing the episode.
    var isMarkedPlayed: Bool
    /// Set when the episode enters listening history.
    var lastListenedAt: Date?
    var isHiddenFromHistory: Bool
    /// Set when you remove the episode from Continue Playing, until you play it again.
    var isRemovedFromContinuePlaying: Bool = false

    @Relationship(deleteRule: .cascade, inverse: \Download.episode)
    var download: Download?

    @Relationship(deleteRule: .nullify, inverse: \PlaylistItem.episode)
    var playlistItems: [PlaylistItem] = []

    init(_ metadata: PodcastEpisode, show: Show?) {
      id = metadata.id
      self.show = show
      title = metadata.title
      summary = metadata.summary
      notes = metadata.notes
      audioURL = metadata.audioURL
      audioMediaType = metadata.audioMediaType
      artworkURL = metadata.artworkURL
      websiteURL = metadata.websiteURL
      publishedAt = metadata.publishedAt
      duration = metadata.duration
      isVideo = metadata.isVideo
      transcriptSources = metadata.transcriptSources
      publisherIdentity = metadata.publisherIdentity
      season = metadata.season
      episodeNumber = metadata.episodeNumber
      kind = metadata.kind
      isListedInFeed = true
      skipsAutomaticDownload = false
      progress = 0
      isMarkedPlayed = false
      isHiddenFromHistory = false
    }
  }

  @Model
  final class Playlist {
    @Attribute(.unique) var id: UUID
    var name: String
    var createdAt: Date
    var displayOrder: EpisodeOrder
    var playbackOrder: EpisodeOrder

    @Relationship(deleteRule: .cascade, inverse: \PlaylistItem.playlist)
    var items: [PlaylistItem] = []

    init(id: UUID = UUID(), name: String, orders: EpisodeOrders, createdAt: Date = .now) {
      self.id = id
      self.name = name
      self.createdAt = createdAt
      displayOrder = orders.display
      playbackOrder = orders.playback
    }
  }

  @Model
  final class PlaylistItem {
    @Attribute(.unique) var id: UUID
    var playlist: Playlist?
    var episode: Episode?
    var rank: Int

    init(id: UUID = UUID(), episode: Episode, rank: Int) {
      self.id = id
      self.episode = episode
      self.rank = rank
    }
  }

  @Model
  final class Download {
    enum Status: String, Codable, Sendable {
      case transferring, available, failed
    }

    @Attribute(.unique) var id: UUID
    var episode: Episode?
    /// The publisher's media URL when the transfer started.
    var sourceURL: URL
    var sourceDuration: TimeInterval?
    var requestedAt: Date
    var status: Status
    var failureReason: String?
    var isAutomatic: Bool
    var file: DownloadFile?

    init(episode: Episode, isAutomatic: Bool, requestedAt: Date = .now) {
      id = UUID()
      self.episode = episode
      sourceURL = episode.audioURL
      sourceDuration = episode.duration
      self.requestedAt = requestedAt
      status = .transferring
      self.isAutomatic = isAutomatic
    }
  }
}

/// A show's place remembers which of its episodes were listed when it started.
enum PodvelinSchemaV10: VersionedSchema {
  static let versionIdentifier = Schema.Version(10, 0, 0)

  static var models: [any PersistentModel.Type] {
    [
      PodvelinSchemaV9.Show.self, PodvelinSchemaV9.Episode.self, PodvelinSchemaV9.Playlist.self,
      PodvelinSchemaV9.PlaylistItem.self, PlaybackContextRecord.self,
      PodvelinSchemaV3.UpNextRecord.self, PodvelinSchemaV9.Download.self,
      PodvelinSchemaV1.FeedAlias.self,
    ]
  }

  @Model
  final class PlaybackContextRecord {
    @Attribute(.unique) var key: String
    var state: ContextPlayback
    var isActive: Bool
    /// The position recorded while the context played, before `PlaybackJournal` recorded it.
    var checkpoint: PlaybackCheckpoint?
    /// The show's filter when it started, whose episodes it goes on through. `nil` for other
    /// contexts, and for shows started before this was kept.
    var filter: EpisodeFilter?

    init(context: PlaybackContextID, state: ContextPlayback) {
      key = context.key
      self.state = state
      isActive = false
    }
  }
}

/// Where a finished download is stored.
enum DownloadFile: Codable, Hashable, Sendable {
  /// A progressive file in the app's download directory.
  case media(String)
  /// An HLS package, as a path relative to the app's home directory.
  case stream(String)
}
