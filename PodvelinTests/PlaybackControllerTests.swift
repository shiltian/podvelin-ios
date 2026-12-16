import Foundation
import SwiftData
import Testing

@testable import Podvelin

@MainActor
struct PlaybackControllerTests {
  private func controller(
    in context: ModelContext, starting entries: [PlaybackEntry], at id: String,
    as place: PlaybackContextID, position: Double
  ) -> PlaybackController {
    let queue = PlaybackQueue(context: context)
    queue.start(place, entries: entries, startingAt: id, position: position)
    let defaults = UserDefaults(suiteName: "PodvelinTests.\(UUID().uuidString)")!
    return PlaybackController(queue: queue, preferences: AppPreferences(defaults: defaults))
  }

  /// The speed button steps through the speeds, back to the slowest after the fastest, and
  /// changes the show's own speed when it has one.
  @Test func speedStepsThroughTheSpeeds() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episode = Episode(Fixtures.episode("e1", published: .now), show: show)
    context.insert(episode)
    let playback = controller(
      in: context, starting: [PlaybackEntry(episode: episode)], at: "e1",
      as: .episode("e1"), position: 0)

    playback.stepRate()
    #expect(playback.rate == 1.25 && playback.defaultRate == 1.25)
    playback.setShowRate(3, for: show)
    playback.stepRate()
    #expect(playback.rate == 0.5 && show.playbackRate == 0.5)
    #expect(playback.defaultRate == 1.25)
  }

  /// Swiping across the speed moves it one speed either way, stops at the fastest and the
  /// slowest, and changes the show's own speed when it has one.
  @Test func swipingAdjustsTheSpeed() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episode = Episode(Fixtures.episode("e1", published: .now), show: show)
    context.insert(episode)
    let playback = controller(
      in: context, starting: [PlaybackEntry(episode: episode)], at: "e1",
      as: .episode("e1"), position: 0)

    playback.adjustRate(faster: true)
    #expect(playback.rate == 1.25 && playback.defaultRate == 1.25)
    playback.adjustRate(faster: false)
    playback.adjustRate(faster: false)
    #expect(playback.rate == 0.75 && playback.defaultRate == 0.75)
    playback.adjustRate(faster: false)
    playback.adjustRate(faster: false)
    #expect(playback.rate == 0.5)

    playback.setShowRate(2.5, for: show)
    playback.adjustRate(faster: true)
    playback.adjustRate(faster: true)
    #expect(playback.rate == 3 && show.playbackRate == 3)
    playback.adjustRate(faster: false)
    #expect(playback.rate == 2.5 && show.playbackRate == 2.5)
    #expect(playback.defaultRate == 0.5)
  }

  /// Deleting the playing playlist but keeping listening keeps the episode as it was, on its
  /// own, with its sleep timer.
  @Test func keepListeningAfterDeletingThePlaylist() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let episode = Episode(Fixtures.episode("e1", published: .now), show: nil)
    context.insert(episode)
    let playlist = PlaybackContextID.playlist(UUID())
    let playback = controller(
      in: context, starting: [PlaybackEntry(episode: episode, id: "item")], at: "item",
      as: playlist, position: 30)
    playback.sleepAtEpisodeEnd()

    playback.removeContext(playlist, continueEpisode: true)
    #expect(playback.context == .episode("e1") && playback.isLoaded(.episode(episode)))
    #expect(playback.position == 30)
    #expect(playback.sleepTimer.stopsAtEpisodeEnd)
    #expect(playback.queue.record(for: playlist) == nil)
  }

  /// A queued episode, once chosen, is what's loaded, as CarPlay waits for it to be.
  @Test func chosenQueueItemIsLoaded() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episodes = ["e1", "e2", "x"].map { id in
      let episode = Episode(Fixtures.episode(id, published: .now), show: show)
      context.insert(episode)
      return episode
    }
    let playback = controller(
      in: context, starting: episodes.prefix(2).map { PlaybackEntry(episode: $0) }, at: "e1",
      as: .show(show.id), position: 0)
    playback.addToQueue(episodes[2])
    let queued = try #require(playback.queue.items.first)
    #expect(queued.isManual && !playback.isLoaded(.queued(queued)))

    playback.selectQueueItem(queued.id)
    #expect(playback.isLoaded(.queued(queued)))
    // The show's place and what follows it aren't.
    let following = playback.queue.items
    #expect(following.map(\.entry.episode.id) == ["e1", "e2"])
    #expect(!following.contains { playback.isLoaded(.queued($0)) })
  }

  /// A playlist's place reads the playing position while the player has it, though the
  /// stored place only moves when playback pauses.
  @Test func loadedPlaceShowsThePlayingPosition() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let entries = (1...2).map { index in
      let episode = Episode(Fixtures.episode("e\(index)", published: .now), show: show)
      context.insert(episode)
      return PlaybackEntry(episode: episode)
    }
    let playlist = PlaybackContextID.playlist(UUID())
    let playback = controller(
      in: context, starting: entries, at: "e1", as: playlist, position: 100)

    let episode = entries[0].episode
    playback.seek(episode, to: 300, in: episode.mediaEdition) {}
    #expect(playback.queue.resumePoint(for: playlist)?.position == 100)
    #expect(playback.resumePoint(for: playlist)?.position == 300)
  }

  /// A transcript's line plays its episode the way the transcript was opened for, then moves
  /// there. When that doesn't start the episode, nothing moves.
  @Test func transcriptLinePlaysTheEpisodeAsOpened() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let entries = (1...2).map { index in
      let episode = Episode(Fixtures.episode("e\(index)", published: .now), show: nil)
      context.insert(episode)
      return PlaybackEntry(episode: episode)
    }
    let playlist = PlaybackContextID.playlist(UUID())
    let playback = controller(
      in: context, starting: entries, at: "e1", as: playlist, position: 100)
    let second = entries[1].episode

    playback.seek(second, to: 50, in: second.mediaEdition) {}
    #expect(playback.currentEpisode?.id == "e1" && playback.position == 100)
    playback.seek(second, to: 50, in: second.mediaEdition) {
      playback.play(context: playlist, entries: entries, startingAt: "e2")
    }
    #expect(playback.context == playlist && playback.currentEpisode?.id == "e2")
    #expect(playback.position == 50)
  }

  /// Moving to a time before the episode loads, as from the Lock Screen after launch, moves
  /// its place.
  @Test func seekingBeforeLoadingMovesThePlace() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episode = Episode(Fixtures.episode("e1", published: .now), show: show)
    context.insert(episode)
    let playback = controller(
      in: context, starting: [PlaybackEntry(episode: episode)], at: "e1", as: .show(show.id),
      position: 100)

    playback.seek(to: 300)
    #expect(playback.queue.resumePoint(for: .show(show.id))?.position == 300)
    #expect(episode.progress == 300)
  }
}
