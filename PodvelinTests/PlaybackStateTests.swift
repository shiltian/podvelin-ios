import Foundation
import Testing

@testable import Podvelin

struct ContextPlaybackTests {
  private let entries = (1...5).map { PlaybackReference(id: "e\($0)", episodeID: "e\($0)") }
  private let now = Date(timeIntervalSince1970: 1_000)

  @Test func startBuildsTheContinuationAfterTheChosenEntry() throws {
    let state = try #require(
      ContextPlayback(entries: entries, startingAt: "e2", position: 0, now: now))
    #expect(state.current?.episodeID == "e2")
    #expect(state.upcoming.map(\.episodeID) == ["e3", "e4", "e5"])
  }

  @Test func movingOnTakesTheNextEpisodeAsTheAnchor() throws {
    var state = try #require(
      ContextPlayback(entries: entries, startingAt: "e1", position: 30, now: now))
    let advanced = state.advance(now: now, skipping: { $0.id == "e2" })
    #expect(advanced)
    #expect(state.current?.episodeID == "e3")
    #expect(state.anchor.episodeID == "e3")
    #expect(state.position == 0)
  }

  @Test func playbackOrderChangesKeepTheCurrentItemAndPosition() throws {
    var state = try #require(
      ContextPlayback(entries: entries, startingAt: "e3", position: 60, now: now))
    let reordered = state.updateContinuation(entries.reversed())
    #expect(reordered)
    #expect(state.current?.episodeID == "e3")
    #expect(state.position == 60)
    #expect(state.upcoming.map(\.episodeID) == ["e2", "e1"])
  }

  @Test func removedUpcomingItemsStayRemovedAfterRefresh() throws {
    var state = try #require(
      ContextPlayback(entries: entries, startingAt: "e1", position: 0, now: now))
    let removed = state.removeUpcoming("e2")
    #expect(removed)
    _ = state.updateContinuation(entries)
    #expect(state.upcoming.map(\.episodeID) == ["e3", "e4", "e5"])
  }

  @Test func aRemovedCurrentItemContinuesFromWhatFollowedIt() throws {
    var state = try #require(
      ContextPlayback(entries: entries, startingAt: "e2", position: 0, now: now))
    _ = state.updateContinuation(entries.filter { $0.id != "e2" })
    #expect(state.current?.episodeID == "e2")
    #expect(state.upcoming.map(\.episodeID) == ["e3", "e4", "e5"])
  }

  @Test func contextKeysRoundTrip() {
    let ids: [PlaybackContextID] = [.episode("a:b"), .show("s"), .playlist(UUID())]
    for id in ids { #expect(PlaybackContextID(key: id.key) == id) }
    #expect(PlaybackContextID(key: "unknown:1") == nil)
  }
}
