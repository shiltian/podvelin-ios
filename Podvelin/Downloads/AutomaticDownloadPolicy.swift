import Foundation

enum AutomaticDownloadPolicy: String, CaseIterable, Codable, Identifiable, Sendable {
  case off, latest, latestTwo, latestThree, latestFive, latestTen
  case lastDay, lastWeek, lastTwoWeeks, lastMonth, allNew

  var id: Self { self }

  var title: String {
    switch self {
    case .off: String(localized: "Off")
    case .latest: String(localized: "Latest Episode")
    case .latestTwo: String(localized: "2 Latest Episodes")
    case .latestThree: String(localized: "3 Latest Episodes")
    case .latestFive: String(localized: "5 Latest Episodes")
    case .latestTen: String(localized: "10 Latest Episodes")
    case .lastDay: String(localized: "Last 24 Hours")
    case .lastWeek: String(localized: "Last 7 Days")
    case .lastTwoWeeks: String(localized: "Last 14 Days")
    case .lastMonth: String(localized: "Last 30 Days")
    case .allNew: String(localized: "All New Episodes")
    }
  }

  var episodeLimit: Int? {
    switch self {
    case .latest: 1
    case .latestTwo: 2
    case .latestThree: 3
    case .latestFive: 5
    case .latestTen: 10
    default: nil
    }
  }

  func cutoff(at date: Date) -> Date? {
    let days: TimeInterval
    switch self {
    case .lastDay: days = 1
    case .lastWeek: days = 7
    case .lastTwoWeeks: days = 14
    case .lastMonth: days = 30
    default: return nil
    }
    return date.addingTimeInterval(-days * 86_400)
  }
}

/// The publisher fields automatic downloads depend on, shared by feed values and stored
/// episodes.
protocol ReleasedEpisode {
  var id: String { get }
  var audioURL: URL { get }
  var publishedAt: Date? { get }
}

extension PodcastEpisode: ReleasedEpisode {}
extension Episode: ReleasedEpisode {}

struct AutomaticDownloadRule: Codable, Equatable, Sendable {
  let policy: AutomaticDownloadPolicy
  let enabledAt: Date

  static let off = Self(policy: .off, enabledAt: .distantPast)

  /// The released episodes this rule keeps downloaded, newest first.
  func episodes<Element: ReleasedEpisode>(in episodes: [Element], at date: Date) -> [Element] {
    guard policy != .off else { return [] }
    let began = policy == .allNew ? enabledAt : policy.cutoff(at: date)
    let newest = EpisodeOrder.newest.arrange(episodes, date: \.publishedAt, identifier: \.id)
    let eligible = newest.lazy.filter { episode in
      guard episode.audioURL.scheme?.lowercased() == "https", episode.audioURL.host != nil else {
        return false
      }
      if let published = episode.publishedAt, published > date { return false }
      if let began { return episode.publishedAt.map { $0 >= began } == true }
      return true
    }
    return Array(eligible.prefix(policy.episodeLimit ?? episodes.count))
  }
}

struct DownloadDefaults: Codable, Equatable, Sendable {
  var automatic = AutomaticDownloadRule.off
  var removePlayed = true
}

struct ShowFeedPreferences: Equatable, Sendable {
  let downloads: AutomaticDownloadRule
  let notifyAfter: Date?

  var checksForUpdates: Bool { downloads.policy != .off || notifyAfter != nil }
}
