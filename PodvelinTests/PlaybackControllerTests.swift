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

  /// Deleting the playing playlist leaves the queue's first episode ready to start.
  @Test func queueOutlivesADeletedPlaylist() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let episodes = ["e1", "e2", "x", "y"].map { id in
      let episode = Episode(Fixtures.episode(id, published: .now), show: nil)
      context.insert(episode)
      return episode
    }
    let playlist = PlaybackContextID.playlist(UUID())
    let playback = controller(
      in: context, starting: episodes.prefix(2).map { PlaybackEntry(episode: $0) }, at: "e1",
      as: playlist, position: 30)
    playback.addToQueue(episodes[2])
    playback.addToQueue(episodes[3])

    playback.removeContext(playlist)
    #expect(playback.currentEpisode?.id == "x" && !playback.isPlaybackRequested)
    #expect(playback.queue.items.map(\.entry.episode.id) == ["y"])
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
    #expect(playback.isPlaybackRequested)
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

  /// A paused episode lets go of its download, keeping its place, so the download can be removed.
  /// One that's playing, or another episode's, keeps it.
  @Test(.timeLimit(.minutes(1))) func pausedEpisodeLetsGoOfItsDownload() async throws {
    let file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).mp3")
    try MediaServer.silence(seconds: 60).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let episode = Episode(Fixtures.episode("e1", published: .now), show: nil)
    context.insert(episode)
    let defaults = UserDefaults(suiteName: "PodvelinTests.\(UUID().uuidString)")!
    let playback = PlaybackController(
      queue: PlaybackQueue(context: context), preferences: AppPreferences(defaults: defaults),
      localFile: { _ in file })
    playback.play(episode)
    while !playback.isPlaying { try await Task.sleep(for: .milliseconds(20)) }

    playback.releaseDownload { _ in true }
    #expect(playback.activeLocalURL == file)

    playback.pause()
    playback.seek(to: 20)
    let place = playback.position
    playback.releaseDownload { _ in false }
    #expect(playback.activeLocalURL == file)
    playback.releaseDownload { $0.id == "e1" }
    #expect(playback.activeLocalURL == nil)
    #expect(playback.isCurrent("e1") && playback.position == place)
  }

  /// A show's Play Next queues its latest unplayed episode, or when it plays in sequence, what
  /// its Play starts: its place, or the one after when that's what plays.
  @Test func showsPlayNextFollowsItsPlace() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episodes = (1...4).map {
      Episode(Fixtures.episode("e\($0)", published: Fixtures.date(daysAgo: Double($0))), show: show)
    }
    let other = Episode(Fixtures.episode("other", published: .now), show: nil)
    for episode in episodes + [other] { context.insert(episode) }
    let playback = controller(
      in: context, starting: episodes.map { PlaybackEntry(episode: $0) }, at: "e2",
      as: .show(show.id), position: 60)
    #expect(playback.nextEpisode(of: show, in: .newest)?.id == "e1")
    show.isSerial = true
    #expect(playback.nextEpisode(of: show, in: .newest)?.id == "e3")

    playback.queue.start(other)
    let elsewhere = PlaybackController(
      queue: playback.queue,
      preferences: AppPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!))
    #expect(elsewhere.nextEpisode(of: show, in: .newest)?.id == "e2")
    episodes[1].finish(at: .now)
    #expect(elsewhere.nextEpisode(of: show, in: .newest)?.id == "e3")
  }

  /// A show that plays from its latest episode resumes one you've started, but not one it only
  /// moved on to, so a new release comes first. One that plays in sequence resumes either.
  @Test func showsResumeOnlyStartedEpisodes() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episode = Episode(Fixtures.episode("e1", published: .now), show: show)
    context.insert(episode)
    let playback = controller(
      in: context, starting: [PlaybackEntry(episode: episode)], at: "e1", as: .show(show.id),
      position: 0)
    #expect(!playback.resumes(show, in: .newest))
    #expect(playback.resumes(show, in: .oldest))
    show.isSerial = true
    #expect(playback.resumes(show, in: .newest))
    show.isSerial = false
    playback.queue.checkpoint(30, duration: nil)
    #expect(playback.resumes(show, in: .newest))
  }

  /// When an episode plays on its own, its show's Play Next queues the one after it, not the
  /// show's first unplayed one.
  @Test func showsPlayNextFollowsAnEpisodeOnItsOwn() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    show.isSerial = true
    context.insert(show)
    let episodes = [(1, 1), (1, 2), (2, 1), (2, 2)].map { season, number in
      var metadata = Fixtures.episode("s\(season)e\(number)", published: .now)
      metadata.season = season
      metadata.episodeNumber = number
      return Episode(metadata, show: show)
    }
    for episode in episodes { context.insert(episode) }
    let playback = controller(
      in: context, starting: [PlaybackEntry(episode: episodes[2])], at: "s2e1",
      as: .episode("s2e1"), position: 60)
    #expect(playback.nextEpisode(of: show, in: .oldest)?.id == "s2e2")
  }

  /// Removing an episode from Continue Playing keeps your position, wherever you played it, and
  /// keeps the paused one in the player.
  @Test(arguments: [false, true])
  func removingFromContinuePlayingKeepsThePlace(loaded: Bool) throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episodes = (1...2).map {
      Episode(Fixtures.episode("e\($0)", published: Fixtures.date(daysAgo: Double($0))), show: show)
    }
    let other = Episode(Fixtures.episode("other", published: .now), show: nil)
    for episode in episodes + [other] { context.insert(episode) }
    let playback = controller(
      in: context, starting: episodes.map { PlaybackEntry(episode: $0) }, at: "e1",
      as: .show(show.id), position: 60)
    let queue = playback.queue
    queue.checkpoint(90, duration: nil)
    if !loaded { queue.start(other) }
    let episode = episodes[0]
    #expect(queue.continuations.contains { $0.episode === episode })

    playback.removeFromContinuePlaying(episode)
    #expect(!queue.continuations.contains { $0.episode === episode })
    #expect(!queue.continuations(limit: 1).contains { $0.episode === episode })
    #expect(episode.progress == 90 && !episode.isPlayed && episode.lastListenedAt != nil)
    #expect(queue.resumePoint(for: .show(show.id))?.entry.episode === episode)
    #expect(queue.resumePoint(for: .show(show.id))?.position == 90)

    // An episode played on its own has no place but its own, and is removed too.
    queue.removeContext(.show(show.id))
    #expect(!queue.continuations.contains { $0.episode === episode })
    episode.isRemovedFromContinuePlaying = false
    #expect(queue.continuations.contains { $0.episode === episode })
  }
}
