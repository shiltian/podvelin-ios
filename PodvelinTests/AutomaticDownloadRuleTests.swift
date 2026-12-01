import Foundation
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
    #expect(rule.episodes(in: feed.episodes, at: now).map(\.id) == ["e0", "e1"])
  }

  @Test func timeWindowSelectsEpisodesInsideTheWindow() {
    let rule = AutomaticDownloadRule(policy: .lastWeek, enabledAt: .distantPast)
    #expect(rule.episodes(in: feed.episodes, at: now).map(\.id) == ["e0", "e1", "e2"])
  }

  @Test func allNewStartsWhenTheRuleWasEnabled() {
    let rule = AutomaticDownloadRule(
      policy: .allNew, enabledAt: Fixtures.date(daysAgo: 3, from: now))
    #expect(rule.episodes(in: feed.episodes, at: now).map(\.id) == ["e0", "e1"])
  }

  @Test func offSelectsNothing() {
    #expect(AutomaticDownloadRule.off.episodes(in: feed.episodes, at: now).isEmpty)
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
