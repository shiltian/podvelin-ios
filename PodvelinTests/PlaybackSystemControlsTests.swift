import Foundation
import MediaPlayer
import SwiftData
import Testing

@testable import Podvelin

@MainActor
struct PlaybackSystemControlsTests {
  /// A title the publisher edits while the episode plays replaces the shown one and keeps the
  /// playing position. The show is named once.
  @Test func editedDetailsKeepTheEpisodesTiming() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let show = Show(Fixtures.show)
    container.mainContext.insert(show)
    let episode = Episode(Fixtures.episode("e1", published: .now), show: show)
    container.mainContext.insert(episode)
    let controls = PlaybackSystemControls()
    defer { controls.clear() }

    #expect(controls.setEpisode(episode.metadata))
    controls.update(position: 30, duration: 600, rate: 1, playing: true)
    #expect(!controls.setEpisode(episode.metadata))

    episode.title = "Edited"
    #expect(controls.setEpisode(episode.metadata))
    controls.update(position: 31, duration: 600, rate: 1, playing: true)
    let info = try #require(MPNowPlayingInfoCenter.default().nowPlayingInfo)
    #expect(info[MPMediaItemPropertyTitle] as? String == "Edited")
    #expect(info[MPMediaItemPropertyArtist] as? String == show.title)
    #expect(info[MPMediaItemPropertyAlbumTitle] == nil)
    #expect(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double == 31)
  }

  /// The episode selected at launch shows on the Lock Screen and in the car at its place, and
  /// their controls can start it before anything loads.
  @Test func selectionShowsInNowPlayingBeforeItLoads() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episode = Episode(Fixtures.episode("e1", published: .now), show: show)
    context.insert(episode)
    episode.recordProgress(600, duration: nil, at: .now)
    let queue = PlaybackQueue(context: context)
    queue.start(episode)
    let defaults = UserDefaults(suiteName: "PodvelinTests.\(UUID().uuidString)")!

    let playback = PlaybackController(queue: queue, preferences: AppPreferences(defaults: defaults))
    let info = try #require(MPNowPlayingInfoCenter.default().nowPlayingInfo)
    #expect(info[MPMediaItemPropertyTitle] as? String == episode.title)
    #expect(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double == 600)
    #expect((info[MPNowPlayingInfoPropertyPlaybackRate] as? Double ?? 0) == 0)
    #expect(MPRemoteCommandCenter.shared().playCommand.isEnabled)
    #expect(MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled)

    playback.removeContext(.episode("e1"))
    #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo == nil)
    #expect(!MPRemoteCommandCenter.shared().playCommand.isEnabled)
  }
}
