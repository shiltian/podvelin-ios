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

    playback.seek(to: 300)
    #expect(playback.queue.resumePoint(for: playlist)?.position == 100)
    #expect(playback.resumePoint(for: playlist)?.position == 300)
  }
}
