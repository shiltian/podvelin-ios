import Foundation
import SwiftData
import Testing

@testable import Podvelin

struct AutomaticDownloadRuleTests {
  private let now = Date(timeIntervalSince1970: 1_800_000_000)

  private var feed: PodcastFeed {
    PodcastFeed(
      show: Fixtures.show,
      episodes: [0.5, 2, 5, 10, 40].enumerated().map { index, days in
        Fixtures.episode("e\(index)", published: Fixtures.date(daysAgo: days, from: now))
      } + [Fixtures.episode("insecure", published: now, audio: "http://cdn.example.com/x.mp3")])
  }

  @Test func latestCountSelectsTheNewestSecureEpisodes() {
    let rule = AutomaticDownloadRule(policy: .latestTwo, enabledAt: .distantPast)
    #expect(
      rule.episodes(newestFirst: feed.episodes(in: .newest), at: now).map(\.id) == ["e0", "e1"])
  }

  @Test func timeWindowSelectsEpisodesInsideTheWindow() {
    let rule = AutomaticDownloadRule(policy: .lastWeek, enabledAt: .distantPast)
    #expect(
      rule.episodes(newestFirst: feed.episodes(in: .newest), at: now).map(\.id) == [
        "e0", "e1", "e2",
      ])
  }

  @Test func allNewStartsWhenTheRuleWasEnabled() {
    let rule = AutomaticDownloadRule(
      policy: .allNew, enabledAt: Fixtures.date(daysAgo: 3, from: now))
    #expect(
      rule.episodes(newestFirst: feed.episodes(in: .newest), at: now).map(\.id) == ["e0", "e1"])
  }

  @Test func latestCountReadsOnlyTheEpisodesItNeeds() {
    let episodes = (0..<100).map {
      Fixtures.episode("e\($0)", published: Fixtures.date(daysAgo: Double($0) - 1, from: now))
    }
    var read = 0
    let counted = episodes.lazy.map { episode in
      read += 1
      return episode
    }
    let rule = AutomaticDownloadRule(policy: .latest, enabledAt: .distantPast)
    #expect(rule.episodes(newestFirst: counted, at: now).map(\.id) == ["e1"])
    #expect(read == 2)
  }

  /// A stored show's episodes, read from the store newest first, select what the same
  /// episodes in a feed select: future-dated, undated, and insecure ones included.
  @MainActor @Test func storedShowSelectsWhatItsFeedSelects() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let show = Show(Fixtures.show)
    container.mainContext.insert(show)
    let episodes =
      feed.episodes + [
        Fixtures.episode("future", published: Fixtures.date(daysAgo: -1, from: now)),
        Fixtures.episode("undated-b"), Fixtures.episode("undated-a"),
        Fixtures.episode("tied", published: Fixtures.date(daysAgo: 2, from: now)),
      ]
    for episode in episodes { container.mainContext.insert(Episode(episode, show: show)) }
    try container.mainContext.save()
    let ordered = PodcastFeed(show: Fixtures.show, episodes: episodes).episodes(in: .newest)
    for policy in AutomaticDownloadPolicy.allCases {
      let rule = AutomaticDownloadRule(
        policy: policy, enabledAt: Fixtures.date(daysAgo: 3, from: now))
      #expect(
        rule.episodes(newestFirst: show.newestEpisodes, at: now).map(\.id)
          == rule.episodes(newestFirst: ordered, at: now).map(\.id), "\(policy)")
    }
    let latestTen = AutomaticDownloadRule(policy: .latestTen, enabledAt: .distantPast)
    #expect(
      latestTen.episodes(newestFirst: show.newestEpisodes, at: now).map(\.id)
        == ["e0", "e1", "tied", "e2", "e3", "e4", "undated-a", "undated-b"])
  }

  @Test func offSelectsNothing() {
    #expect(AutomaticDownloadRule.off.episodes(newestFirst: feed.episodes, at: now).isEmpty)
  }
}

struct EpisodeOrderTests {
  @Test func undatedEpisodesFollowDatedOnesInBothDirections() {
    let feed = PodcastFeed(
      show: Fixtures.show,
      episodes: [
        Fixtures.episode("b"),
        Fixtures.episode("new", published: Date(timeIntervalSince1970: 2)),
        Fixtures.episode("a"),
        Fixtures.episode("old", published: Date(timeIntervalSince1970: 1)),
      ])
    #expect(feed.episodes(in: .newest).map(\.id) == ["new", "old", "a", "b"])
    #expect(feed.episodes(in: .oldest).map(\.id) == ["old", "new", "a", "b"])
  }
}
