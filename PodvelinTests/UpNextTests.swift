import Foundation
import SwiftData
import Testing

@testable import Podvelin

/// Up Next is one queue for whatever plays. Its episodes play on their own after the playing
/// episode, and then the show or playlist that was playing goes on from its place.
@MainActor
struct UpNextTests {
  private let container: ModelContainer
  private let context: ModelContext
  private let show: Show
  private let episodes: [Episode]
  private let queue: PlaybackQueue

  init() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    show.followedAt = .now
    context.insert(show)
    let episodes = ["e1", "e2", "e3", "x", "y"].map { id in
      let episode = Episode(Fixtures.episode(id, published: .now), show: nil)
      context.insert(episode)
      return episode
    }
    for episode in episodes.prefix(3) { episode.show = show }
    let queue = PlaybackQueue(context: context)
    queue.start(
      .show(show.id), entries: episodes.prefix(3).map { PlaybackEntry(episode: $0) },
      startingAt: "e1")
    self.container = container
    self.context = context
    self.show = show
    self.episodes = episodes
    self.queue = queue
  }

  private var x: Episode { episodes[3] }
  private var y: Episode { episodes[4] }
  private var place: PlaybackContextID { .show(show.id) }

  @Test func queuedEpisodesPlayBeforeTheShowGoesOn() {
    #expect(queue.enqueue(x, first: false))
    #expect(queue.enqueue(y, first: true))
    #expect(queue.items.map(\.entry.episode.id) == ["y", "x", "e2", "e3"])
    #expect(queue.items.map(\.isManual) == [true, true, false, false])
    // The Queue screen shows the same, reading the show's episodes one at a time.
    #expect(queue.queuedItems + queue.continuation.compactMap(queue.item) == queue.items)

    #expect(queue.advance())
    #expect(queue.current?.episode.id == "y")
    #expect(queue.activeContext == .episode("y"))
    // The show moved past the episode that ended, and continues after Up Next.
    #expect(queue.resumePoint(for: place)?.entry.episode.id == "e2")
    #expect(queue.items.map(\.entry.episode.id) == ["x", "e2", "e3"])
    #expect(queue.queuedItems + queue.continuation.compactMap(queue.item) == queue.items)

    #expect(queue.advance())
    #expect(queue.current?.episode.id == "x")
    #expect(queue.advance())
    #expect(queue.current?.episode.id == "e2")
    #expect(queue.activeContext == place)
    #expect(queue.items.map(\.entry.episode.id) == ["e3"])
  }

  /// Queueing an episode that's already in Up Next moves it, so it plays once.
  @Test func queueingAgainMovesTheEpisode() {
    for episode in [x, y] { #expect(queue.enqueue(episode, first: false)) }
    #expect(queue.enqueue(x, first: false))
    #expect(queue.items.map(\.entry.episode.id) == ["y", "x", "e2", "e3"])
    #expect(queue.enqueue(x, first: true))
    #expect(queue.items.map(\.entry.episode.id) == ["x", "y", "e2", "e3"])
  }

  /// Queueing one of the show's own upcoming episodes plays it once: from Up Next, and the
  /// show goes on after it.
  @Test func queuedShowEpisodesPlayOnce() {
    #expect(queue.enqueue(episodes[1], first: true))
    #expect(queue.items.map(\.entry.episode.id) == ["e2", "e3"])
    #expect(queue.advance())
    #expect(queue.current?.episode.id == "e2")
    #expect(queue.resumePoint(for: place)?.entry.episode.id == "e3")
    #expect(queue.advance())
    #expect(queue.activeContext == place && queue.current?.episode.id == "e3")
  }

  /// Choosing a queued episode of the show plays it once; the show passes over it later.
  @Test func choosingAQueuedShowEpisodePlaysItOnce() throws {
    #expect(queue.enqueue(episodes[2], first: false))
    let item = try #require(queue.items.first)
    #expect(queue.advance(to: item.id))
    #expect(queue.current?.episode.id == "e3")
    #expect(queue.items.map(\.entry.episode.id) == ["e1", "e2"])
    #expect(queue.advance() && queue.current?.episode.id == "e1")
    #expect(queue.advance() && queue.current?.episode.id == "e2")
    #expect(queue.advance() && queue.current == nil)
  }

  /// An episode you play takes it out of Up Next, and the playing episode isn't queued.
  @Test func playingAQueuedEpisodeTakesItOutOfUpNext() {
    for episode in [x, y] { #expect(queue.enqueue(episode, first: false)) }
    queue.start(x)
    #expect(queue.items.map(\.entry.episode.id) == ["y"])
    #expect(queue.enqueue(x, first: true))
    #expect(queue.items.map(\.entry.episode.id) == ["y"])
  }

  /// Playing something else keeps Up Next, which belongs to no show or playlist.
  @Test func upNextOutlastsPlayingSomethingElse() {
    #expect(queue.enqueue(x, first: false))
    queue.start(y)
    #expect(queue.items.map(\.entry.episode.id) == ["x"])
    #expect(queue.advance())
    #expect(queue.current?.episode.id == "x")
    // What you played last continues after Up Next; it had nothing after it.
    #expect(queue.advance())
    #expect(queue.current == nil)
  }

  /// Choosing a queued episode leaves the show where you were, to go on after Up Next.
  @Test func choosingAQueuedEpisodeKeepsTheShowsPlace() throws {
    queue.checkpoint(30, duration: nil)
    #expect(queue.enqueue(x, first: false))
    let item = try #require(queue.items.first)

    #expect(queue.advance(to: item.id))
    #expect(queue.current?.episode.id == "x")
    #expect(queue.resumePoint(for: place)?.entry.episode.id == "e1")
    #expect(queue.resumePoint(for: place)?.position == 30)

    #expect(queue.advance())
    #expect(queue.current?.episode.id == "e1")
    #expect(queue.resumePoint(for: place)?.position == 30)
  }

  /// While queued episodes play, choosing one of the show's upcoming episodes goes back to
  /// the show there.
  @Test func choosingTheShowsNextEpisodeGoesBackToTheShow() throws {
    #expect(queue.enqueue(x, first: false))
    #expect(queue.advance())
    let upcoming = try #require(queue.items.last)
    #expect(upcoming.entry.episode.id == "e3")

    #expect(queue.advance(to: upcoming.id))
    #expect(queue.activeContext == place)
    #expect(queue.current?.episode.id == "e3")
  }

  @Test func reordersAndRemovesOnlyWhatYouQueued() throws {
    for episode in [x, y] { #expect(queue.enqueue(episode, first: false)) }
    let queued = queue.queuedItems.map(\.id)
    #expect(queue.reorderQueue(to: queued.reversed()))
    #expect(queue.items.map(\.entry.episode.id) == ["y", "x", "e2", "e3"])
    #expect(!queue.reorderQueue(to: queued.reversed()))
    // One it doesn't name stays, after the others.
    #expect(!queue.reorderQueue(to: [queued[1]]))

    let first = try #require(queue.items.first)
    #expect(queue.removeQueueItem(first.id))
    #expect(queue.items.map(\.entry.episode.id) == ["x", "e2", "e3"])
  }

  /// Clearing Up Next leaves the show to go on from where it was.
  @Test func clearingUpNextLeavesTheShowToGoOn() {
    for episode in [x, y] { #expect(queue.enqueue(episode, first: false)) }
    #expect(queue.advance())
    #expect(queue.current?.episode.id == "x")

    #expect(queue.clearUpNext())
    #expect(!queue.clearUpNext())
    #expect(queue.items.map(\.entry.episode.id) == ["e2", "e3"])
    #expect(queue.advance())
    #expect(queue.activeContext == place)
    #expect(queue.current?.episode.id == "e2")
  }

  /// Up Next and what continues after it are stored, so a relaunch picks up where it was.
  @Test func upNextAndWhatFollowsItSurviveARelaunch() throws {
    for episode in [x, y] { #expect(queue.enqueue(episode, first: false)) }
    #expect(queue.advance())
    try queue.save()

    let reopened = PlaybackQueue(context: ModelContext(container))
    #expect(reopened.current?.episode.id == "x")
    #expect(reopened.items.map(\.entry.episode.id) == ["y", "e2", "e3"])
    #expect(reopened.advance())
    #expect(reopened.advance())
    #expect(reopened.activeContext == place)
    #expect(reopened.current?.episode.id == "e2")
  }

  /// Played episodes aren't listed after the one playing, since the show passes over them, and
  /// are again once they're unplayed. One you queued plays again, as does one in a playlist.
  @Test func playedEpisodesAreUpNextOnlyWhenQueued() throws {
    let listing = EpisodeListing(showID: show.id, order: .oldest)
    for (index, episode) in episodes.enumerated() {
      episode.publishedAt = Fixtures.date(daysAgo: Double(10 - index))
    }
    func bringUpToDate() throws {
      try context.save()
      let entries = try listing.playbackSequence(filter: .unplayed, in: ModelContext(container))
      queue.updateContinuation(for: place, entries: entries)
    }
    for episode in [episodes[0], episodes[1], x] {
      episode.setPlayed(true, at: .now, addingToHistory: false)
    }
    episodes[2].finish(at: .now)
    #expect(queue.enqueue(x, first: false))
    try bringUpToDate()
    #expect(queue.items.map(\.entry.episode.id) == ["x"])

    episodes[1].setPlayed(false, at: .now, addingToHistory: false)
    try bringUpToDate()
    #expect(queue.items.map(\.entry.episode.id) == ["x", "e2"])

    // A playlist's entries are at hand when it starts.
    episodes[1].setPlayed(true, at: .now, addingToHistory: false)
    queue.start(
      .playlist(UUID()), entries: episodes.prefix(3).map { PlaybackEntry(episode: $0) },
      startingAt: "e1")
    let listed = queue.items.map(\.entry.episode.id)
    #expect(listed == ["x", "e2", "e3"])
    var played: [String] = []
    while queue.advance(), let episode = queue.current?.episode { played.append(episode.id) }
    #expect(played == listed)
  }

  /// A show goes on past an episode you finished elsewhere after the show started.
  @Test func showsPassOverEpisodesFinishedSince() {
    episodes[1].finish(at: .now)
    #expect(queue.next?.episode.id == "e3")
    #expect(queue.advance())
    #expect(queue.current?.episode.id == "e3")
  }

  @Test func keepsTheEpisodesUpNextRefersTo() {
    #expect(queue.enqueue(x, first: false))
    #expect(queue.referencedEpisodeIDs.contains("x"))
  }
}
