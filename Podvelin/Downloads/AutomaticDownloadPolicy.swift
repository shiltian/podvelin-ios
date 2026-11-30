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

struct AutomaticDownloadRule: Codable, Equatable, Sendable {
  let policy: AutomaticDownloadPolicy
  let enabledAt: Date

  static let off = Self(policy: .off, enabledAt: .distantPast)

  func episodes(in feed: PodcastFeed, at date: Date) -> [PodcastEpisode] {
    guard policy != .off else { return [] }
    let began = policy == .allNew ? enabledAt : policy.cutoff(at: date)
    let eligible = feed.episodes(in: .newest).lazy.filter { episode in
      guard episode.audioURL.scheme?.lowercased() == "https", episode.audioURL.host != nil else {
        return false
      }
      if let published = episode.publishedAt, published > date { return false }
      if let began { return episode.publishedAt.map { $0 >= began } == true }
      return true
    }
    return Array(eligible.prefix(policy.episodeLimit ?? feed.episodes.count))
  }
}

struct DownloadDefaults: Codable, Equatable, Sendable {
  var automatic = AutomaticDownloadRule.off
  var removePlayed = true
}

struct ShowDownloadSettings: Codable, Equatable, Sendable {
  var automatic: AutomaticDownloadRule?
  var removePlayed: Bool?
  var notifyAfter: Date?
}

struct ShowFeedPreferences: Equatable, Sendable {
  let downloads: AutomaticDownloadRule
  let notifyAfter: Date?

  var checksForUpdates: Bool { downloads.policy != .off || notifyAfter != nil }
}

struct ShowFeedUpdate: Sendable {
  struct NewReleases: Sendable {
    let count: Int
    let newest: PodcastEpisode
    let publishedAt: Date
  }

  let show: PodcastShow
  let preferences: ShowFeedPreferences
  let fetchedAt: Date
  let downloads: [PodcastEpisode]
  let downloadIDs: Set<PodcastEpisode.ID>
  let newReleases: NewReleases?

  init(feed: PodcastFeed, preferences: ShowFeedPreferences, fetchedAt: Date, now: Date) {
    show = feed.show
    self.preferences = preferences
    self.fetchedAt = fetchedAt
    downloads = preferences.downloads.episodes(in: feed, at: now)
    downloadIDs = Set(downloads.map(\.id))
    guard let after = preferences.notifyAfter else {
      newReleases = nil
      return
    }

    var count = 0
    var newest: (PodcastEpisode, Date)?
    for episode in feed.episodes {
      guard let date = episode.publishedAt, date > after, date <= now else { continue }
      count += 1
      if newest.map({ $0.1 < date }) != false { newest = (episode, date) }
    }
    newReleases = newest.map { NewReleases(count: count, newest: $0.0, publishedAt: $0.1) }
  }
}
