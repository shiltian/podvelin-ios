import Foundation

struct PodcastShow: Codable, Hashable, Identifiable, Sendable {
  let id: String
  let title: String
  let author: String
  let summary: String
  let feedURL: URL
  var artworkURL: URL?
  var websiteURL: URL? = nil
  var directoryID: Int? = nil
  var isSerial: Bool = false
  /// The language the publisher says the show is in, such as `en-us`.
  var language: String? = nil

  var applePodcastsURL: URL? {
    guard let directoryID, directoryID > 0 else { return nil }
    return URL(string: "https://podcasts.apple.com/podcast/id\(directoryID)")
  }
}

struct EpisodeTranscriptSource: Codable, Hashable, Sendable {
  let url: URL
  let mediaType: String
  let language: String?
}

struct PodcastEpisode: Codable, Hashable, Identifiable, Sendable {
  let id: String
  let showID: String
  let showTitle: String
  let title: String
  let summary: String
  let audioURL: URL
  /// The episode's own artwork, when the publisher gives it one apart from its show's.
  let artworkURL: URL?
  let publishedAt: Date?
  let duration: TimeInterval?
  let transcriptSources: [EpisodeTranscriptSource]
  var websiteURL: URL? = nil
  var isVideo: Bool = false
  var audioMediaType: String? = nil
  var publisherIdentity: String? = nil
  /// Show notes as Markdown that keeps the publisher's links, when they include any.
  var notes: String? = nil
  var season: Int? = nil
  var episodeNumber: Int? = nil
  /// The episode's type, when the publisher gives one. Others are full episodes.
  var kind: EpisodeKind? = nil
  /// The show's artwork, which shows for episodes without their own.
  var showArtworkURL: URL? = nil
}

/// What an episode is to its show, as the publisher's `itunes:episodeType` says.
enum EpisodeKind: String, Codable, Hashable, Sendable {
  case full, trailer, bonus
}

extension PodcastEpisode {
  /// The artwork shown for the episode: its own, or else its show's.
  var effectiveArtworkURL: URL? { artworkURL ?? showArtworkURL }

  /// How a publisher identifies an episode across feed edits: its GUID, or the address of
  /// its media when it has none.
  static func publisherIdentity(guid: String?, mediaURL: URL?) -> String? {
    if let guid, !guid.isEmpty { return PodcastURL.digest("guid:\(guid)") }
    return mediaURL.map { PodcastURL.digest("url:\($0.absoluteString)") }
  }
}

struct PodcastFeed: Codable, Hashable, Sendable {
  let show: PodcastShow
  let episodes: [PodcastEpisode]

  func episodes(in order: EpisodeOrder) -> [PodcastEpisode] {
    order.arrange(episodes, date: \.publishedAt, identifier: \.id)
  }
}

enum EpisodeOrder: String, CaseIterable, Codable, Identifiable, Sendable {
  case manual
  case newest
  case oldest

  var id: Self { self }

  var title: String {
    switch self {
    case .manual: "Manual"
    case .newest: "Newest First"
    case .oldest: "Oldest First"
    }
  }

  /// Orders by publication date. Undated items follow dated ones in both directions, and
  /// ties keep a stable order by identifier. Manual order keeps the given order.
  func arrange<Element>(
    _ elements: [Element], date: (Element) -> Date?, identifier: (Element) -> String
  ) -> [Element] {
    guard self != .manual else { return elements }
    return elements.sorted { lhs, rhs in
      switch (date(lhs), date(rhs)) {
      case (let left?, let right?) where left != right:
        return self == .newest ? left > right : left < right
      case (.some, nil):
        return true
      case (nil, .some):
        return false
      default:
        return identifier(lhs) < identifier(rhs)
      }
    }
  }
}

enum EpisodeOrderField: Equatable, Sendable {
  case display, playback

  var keyPath: WritableKeyPath<EpisodeOrders, EpisodeOrder> {
    switch self {
    case .display: \.display
    case .playback: \.playback
    }
  }
}

struct EpisodeOrders: Codable, Hashable, Sendable {
  var display: EpisodeOrder
  var playback: EpisodeOrder

  static let episodic = Self(display: .newest, playback: .newest)
  /// Serial shows are listed and played from the first episode, as Apple Podcasts does.
  static let serial = Self(display: .oldest, playback: .oldest)
  static let manual = Self(display: .manual, playback: .manual)
}
