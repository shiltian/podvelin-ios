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
    playback.seek(episode, to: 300, in: episode.mediaEdition)
    #expect(playback.queue.resumePoint(for: playlist)?.position == 100)
    #expect(playback.resumePoint(for: playlist)?.position == 300)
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
