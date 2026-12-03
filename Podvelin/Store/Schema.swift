import Foundation
import SwiftData

typealias Show = PodvelinSchemaV1.Show
typealias Episode = PodvelinSchemaV1.Episode
typealias Playlist = PodvelinSchemaV1.Playlist
typealias PlaylistItem = PodvelinSchemaV1.PlaylistItem
typealias PlaybackContextRecord = PodvelinSchemaV2.PlaybackContextRecord
typealias Download = PodvelinSchemaV1.Download
typealias FeedAlias = PodvelinSchemaV1.FeedAlias

/// Every show, episode, playlist, listening position, and download lives in this one store.
/// Feed refreshes update the same records the library, player, and downloads use.
///
/// Each later version redeclares only the models it changes.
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
      Show.self, Episode.self, Playlist.self, PlaylistItem.self, PlaybackContextRecord.self,
      Download.self, FeedAlias.self,
    ]
  }

  /// The saved place, continuation, and Play Next items of one show, playlist, or episode.
  @Model
  final class PlaybackContextRecord {
    @Attribute(.unique) var key: String
    var state: ContextPlayback
    var isActive: Bool
    /// The position recorded while the context plays. It's kept out of `state`, which
    /// everything showing the queue reads, so steady listening doesn't rewrite the queue.
    var checkpoint: PlaybackCheckpoint?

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
