import Foundation
import Testing

@testable import Podvelin

struct PlaybackStateTests {
  private let entries = (1...5).map { PlaybackEntry(episode: Fixtures.episode("e\($0)")) }

  @Test func startBuildsTheContinuationAfterTheChosenEntry() {
    var state = PlaybackState()
    let started = state.start(.show("s"), entries: entries, startingAt: "e2")
    #expect(started)
    #expect(state.current?.current?.episodeID == "e2")
    #expect(state.current?.upcoming.map(\.episodeID) == ["e3", "e4", "e5"])
  }

  @Test func queuedEpisodesPlayBeforeTheContinuation() {
    var state = PlaybackState()
    _ = state.start(.show("s"), entries: entries, startingAt: "e1")
    let queuedLast = state.enqueue(Fixtures.episode("x"), first: false)
    #expect(queuedLast)
    let queuedFirst = state.enqueue(Fixtures.episode("y"), first: true)
    #expect(queuedFirst)
    let finishedFirst = state.advance(completed: true)
    #expect(finishedFirst)
    #expect(state.current?.current?.episodeID == "y")
    let advancedToSecond = state.advance()
    #expect(advancedToSecond)
    #expect(state.current?.current?.episodeID == "x")
    let advancedToContinuation = state.advance()
    #expect(advancedToContinuation)
    #expect(state.current?.current?.episodeID == "e2")
    #expect(state.history["e1"]?.isPlayed == true)
  }

  @Test func contextsKeepIndependentPositions() {
    var state = PlaybackState()
    _ = state.start(.show("s"), entries: entries, startingAt: "e3")
    _ = state.checkpoint(1_422)
    _ = state.start(.playlist(UUID()), entries: entries, startingAt: "e3")
    _ = state.checkpoint(495)
    #expect(state.contexts[.show("s")]?.position == 1_422)
    let resumed = state.resume(.show("s"))
    #expect(resumed)
    #expect(state.current?.position == 1_422)
  }

  @Test func playbackOrderChangesKeepTheCurrentItemAndPosition() {
    var state = PlaybackState()
    _ = state.start(.show("s"), entries: entries, startingAt: "e3")
    _ = state.checkpoint(60)
    let reordered = state.updateContinuation(for: .show("s"), entries: entries.reversed())
    #expect(reordered)
    #expect(state.current?.current?.episodeID == "e3")
    #expect(state.current?.position == 60)
    #expect(state.current?.upcoming.map(\.episodeID) == ["e2", "e1"])
  }

  @Test func removedUpcomingItemsStayRemovedAfterRefresh() {
    var state = PlaybackState()
    _ = state.start(.show("s"), entries: entries, startingAt: "e1")
    let removed = state.removeQueueItem("e2")
    #expect(removed)
    _ = state.updateContinuation(for: .show("s"), entries: entries)
    #expect(state.current?.upcoming.map(\.episodeID) == ["e3", "e4", "e5"])
  }

  @Test func markingPlayedResetsProgress() {
    var state = PlaybackState()
    _ = state.start(.episode("e1"), entries: [entries[0]], startingAt: "e1")
    _ = state.checkpoint(300)
    state.setPlayed(true, for: entries[0].episode)
    #expect(state.history["e1"]?.isPlayed == true)
    #expect(state.history["e1"]?.savedProgress?.position == 0)
  }
}
