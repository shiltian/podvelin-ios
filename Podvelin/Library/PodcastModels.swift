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
  let artworkURL: URL?
  let publishedAt: Date?
  let duration: TimeInterval?
  let transcriptSources: [EpisodeTranscriptSource]
  var websiteURL: URL? = nil
  var isVideo: Bool = false
  var audioMediaType: String? = nil
  var publisherIdentity: String? = nil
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

  fileprivate func arrange<Element>(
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

  func arrange(_ entries: [PlaylistEntry]) -> [PlaylistEntry] {
    arrange(entries, date: \.episode.publishedAt, identifier: { $0.id.uuidString })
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
  static let serial = Self(display: .newest, playback: .oldest)
  static let manual = Self(display: .manual, playback: .manual)
}

struct PlaylistItem: Codable, Hashable, Identifiable, Sendable {
  let id: UUID
  let episodeID: PodcastEpisode.ID
}

struct PodcastPlaylist: Codable, Hashable, Identifiable, Sendable {
  let id: UUID
  var name: String
  var items: [PlaylistItem]
  var orders: EpisodeOrders
}

struct PlaylistEntry: Hashable, Identifiable, Sendable {
  let item: PlaylistItem
  let episode: PodcastEpisode

  var id: PlaylistItem.ID { item.id }
}
