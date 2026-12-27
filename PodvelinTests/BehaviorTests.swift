import Foundation
import SwiftData
import Testing

@testable import Podvelin

/// The rules in docs/behavior.md, each across the states it depends on.
@MainActor
struct BehaviorTests {
  private let container: ModelContainer
  private var context: ModelContext { container.mainContext }

  init() throws { container = try PodvelinStore.makeContainer(inMemory: true) }

  /// A followed show with episodes e1, the oldest, to e4, numbered in one season.
  private func makeShow(serial: Bool) -> (Show, [Episode]) {
    let show = Show(Fixtures.show)
    show.isSerial = serial
    show.followedAt = .now
    context.insert(show)
    let episodes = (1...4).map { number in
      var metadata = Fixtures.episode(
        "e\(number)", published: Fixtures.date(daysAgo: Double(5 - number)))
      metadata.season = 1
      metadata.episodeNumber = number
      return Episode(metadata, show: show)
    }
    for episode in episodes { context.insert(episode) }
    return (show, episodes)
  }

  private func player(_ queue: PlaybackQueue) -> PlaybackController {
    PlaybackController(
      queue: queue,
      preferences: AppPreferences(
        defaults: UserDefaults(suiteName: "PodvelinTests.\(UUID().uuidString)")!))
  }

  struct Start: CustomTestStringConvertible, Sendable {
    let serial: Bool
    let order: EpisodeOrder
    let played: [Int]
    let starts: String
    var testDescription: String {
      "\(serial ? "serial" : "episodic"), \(order), played \(played) starts \(starts)"
    }
  }

  /// "Play without a place"
  @Test(arguments: [
    Start(serial: false, order: .newest, played: [], starts: "e4"),
    Start(serial: false, order: .newest, played: [4], starts: "e3"),
    Start(serial: false, order: .newest, played: [1, 2, 3, 4], starts: "e4"),
    Start(serial: false, order: .oldest, played: [], starts: "e1"),
    Start(serial: false, order: .oldest, played: [1], starts: "e2"),
    Start(serial: false, order: .oldest, played: [1, 2, 3, 4], starts: "e1"),
    Start(serial: true, order: .oldest, played: [], starts: "e1"),
    Start(serial: true, order: .oldest, played: [1, 2], starts: "e3"),
    Start(serial: true, order: .oldest, played: [1, 2, 3, 4], starts: "e1"),
    Start(serial: true, order: .newest, played: [4], starts: "e3"),
  ])
  func playStarts(_ rule: Start) {
    let (show, episodes) = makeShow(serial: rule.serial)
    for number in rule.played { episodes[number - 1].finish(at: .now) }
    #expect(show.startingEpisode(in: rule.order)?.id == rule.starts)
    // The button says Latest Episode only when that's what it plays.
    let startsWithLatest = show.playsFromLatest(in: rule.order) && rule.starts == "e4"
    #expect(show.startsWithLatest(in: rule.order) == startsWithLatest)

    // Someone who doesn't follow the show starts with its trailer, whatever else is played.
    show.followedAt = nil
    var metadata = Fixtures.episode("trailer", published: Fixtures.date(daysAgo: 9))
    metadata.kind = .trailer
    context.insert(Episode(metadata, show: show))
    #expect(show.startingEpisode(in: rule.order)?.id == "trailer")
    #expect(!show.startsWithLatest(in: rule.order))
  }

  /// "Resume": a place that's started always resumes. One a show only moved on to resumes
  /// unless the show plays from its latest episode.
  @Test(arguments: [false, true], [EpisodeOrder.newest, .oldest])
  func resume(serial: Bool, order: EpisodeOrder) {
    for position in [0.0, 60] {
      let queue = PlaybackQueue(context: context)
      let (show, episodes) = makeShow(serial: serial)
      queue.start(
        .show(show.id), entries: episodes.map { PlaybackEntry(episode: $0) }, startingAt: "e2",
        position: position)
      let playsFromLatest = !serial && order == .newest
      #expect(player(queue).resumes(show, in: order) == (position > 0 || !playsFromLatest))
      queue.removeContext(.show(show.id))
      context.delete(show)
      for episode in episodes { context.delete(episode) }
    }
  }

  /// "Played": finishing is done for shows, and marking is done everywhere.
  @Test func playedAndDone() {
    let (show, episodes) = makeShow(serial: false)
    let playlist = PlaybackContextID.playlist(UUID())
    episodes[0].finish(at: .now)
    #expect(episodes[0].isDone(in: .show(show.id)) && !episodes[0].isDone(in: playlist))
    episodes[1].setPlayed(true, at: .now, addingToHistory: false)
    #expect(episodes[1].isDone(in: .show(show.id)) && episodes[1].isDone(in: playlist))
    episodes[0].recordProgress(10, duration: nil, at: .now)
    #expect(!episodes[0].isPlayed)
  }

  /// "New Episodes" and "Continue Playing" never list the same episode, whichever way it was
  /// marked, once something else is loaded.
  @Test func markingLeavesAnEpisodeInOneList() throws {
    let (show, episodes) = makeShow(serial: false)
    let latest = episodes[3]
    let queue = PlaybackQueue(context: context)
    queue.start(
      .show(show.id), entries: [PlaybackEntry(episode: latest)], startingAt: "e4", position: 0)
    queue.checkpoint(500, duration: nil)
    queue.start(episodes[0])
    try queue.save()
    func lists() throws -> (new: Bool, continuing: Bool) {
      try context.save()
      return (
        try EpisodeList.newEpisodes(in: context).contains(latest.persistentModelID),
        queue.continuations.contains { $0.episode === latest }
      )
    }
    #expect(try lists() == (false, true))
    let playback = player(queue)
    playback.removeFromContinuePlaying(latest)
    #expect(try lists() == (false, false))
    latest.isRemovedFromContinuePlaying = false
    latest.setPlayed(true, at: .now, addingToHistory: true)
    playback.episodesMarked([latest], played: true)
    #expect(try lists() == (false, false))
    latest.setPlayed(false, at: .now, addingToHistory: true)
    playback.episodesMarked([latest], played: false)
    #expect(try lists() == (true, false))
  }

  /// Marking a whole show unplayed leaves the episodes you're partway through where they are.
  @Test func markingUnplayedKeepsPlacesInProgress() {
    let (show, episodes) = makeShow(serial: false)
    let queue = PlaybackQueue(context: context)
    queue.start(
      .show(show.id), entries: episodes.map { PlaybackEntry(episode: $0) }, startingAt: "e2",
      position: 0)
    queue.checkpoint(500, duration: nil)
    queue.start(episodes[0])
    player(queue).episodesMarked(episodes, played: false)
    #expect(queue.resumePoint(for: .show(show.id))?.position == 500)
  }

  /// Marking an episode played takes it out of the queue before the player moves on. Marking
  /// one unplayed doesn't, and a played episode can be queued to hear again.
  @Test func markingPlayedLeavesTheQueue() {
    let (_, episodes) = makeShow(serial: false)
    let queue = PlaybackQueue(context: context)
    queue.start(episodes[0])
    let playback = player(queue)
    for episode in episodes.dropFirst() { playback.addToQueue(episode) }
    func mark(_ marked: [Episode], played: Bool) {
      for episode in marked { episode.setPlayed(played, at: .now, addingToHistory: false) }
      playback.episodesMarked(marked, played: played)
    }

    mark([episodes[0], episodes[1]], played: true)
    #expect(playback.currentEpisode === episodes[2])
    #expect(queue.items.map(\.entry.episode.id) == ["e4"])
    playback.addToQueue(episodes[1])
    #expect(queue.isQueued("e2"))
    mark([episodes[1]], played: false)
    #expect(queue.isQueued("e2"))
  }

  /// "What plays next": a show goes on through the episodes it listed when it started, and
  /// changing its filter doesn't change that. Bringing it up to date keeps to them too.
  @Test(
    arguments: [
      (EpisodeFilter.all, ["e2", "e3", "e4"]), (.unplayed, ["e4"]), (.saved, ["e3"]),
      (.downloaded, ["e2", "e4"]),
    ], [false, true])
  func showsGoOnThroughTheListTheyStartedFrom(
    _ rule: (filter: EpisodeFilter, plays: [String]), broughtUpToDate: Bool
  ) throws {
    let (show, episodes) = makeShow(serial: false)
    let place = PlaybackContextID.show(show.id)
    let queue = PlaybackQueue(context: context)
    episodes[1].finish(at: Fixtures.date(daysAgo: 1))
    episodes[2].finish(at: Fixtures.date(daysAgo: 1))
    episodes[2].savedAt = .now
    for episode in [episodes[1], episodes[3]] {
      let download = Download(episode: episode, isAutomatic: false)
      download.status = .available
      context.insert(download)
    }
    show.chosenEpisodeFilter = rule.filter
    queue.start(place, entries: episodes.map { PlaybackEntry(episode: $0) }, startingAt: "e1")
    for filter in EpisodeFilter.allCases where filter != rule.filter {
      show.chosenEpisodeFilter = filter
    }
    try queue.save()
    if broughtUpToDate {
      let filter = try #require(queue.record(for: place)?.filter)
      let sequence = try EpisodeListing(showID: show.id, order: .oldest)
        .playbackSequence(filter: filter, in: ModelContext(container))
      #expect(!queue.updateContinuation(for: place, entries: sequence))
    }
    #expect(queue.items.map(\.entry.episode.id) == rule.plays)
    var played: [String] = []
    while queue.advance(), let episode = queue.current?.episode { played.append(episode.id) }
    #expect(played == rule.plays)
  }

  /// A show that got to an episode played before stays at it while something else plays, and
  /// goes on once it's played again.
  @Test func showsStayAtAPlayedEpisode() {
    let (show, episodes) = makeShow(serial: true)
    show.chosenEpisodeFilter = .all
    let place = PlaybackContextID.show(show.id)
    let queue = PlaybackQueue(context: context)
    episodes[1].finish(at: Fixtures.date(daysAgo: 1))
    queue.start(place, entries: episodes.map { PlaybackEntry(episode: $0) }, startingAt: "e1")
    #expect(queue.advance())
    queue.start(episodes[3])
    #expect(queue.resumePoint(for: place)?.entry.id == "e2")
    episodes[1].finish(at: .now)
    #expect(queue.resumePoint(for: place)?.entry.id == "e3")
  }

  /// A playlist goes on through everything in it, however it was played, and stays at an
  /// episode played before it got there.
  @Test func playlistsPlayEverythingInThem() {
    let (_, episodes) = makeShow(serial: false)
    let place = PlaybackContextID.playlist(UUID())
    let queue = PlaybackQueue(context: context)
    episodes[1].setPlayed(true, at: Fixtures.date(daysAgo: 1), addingToHistory: false)
    episodes[2].finish(at: Fixtures.date(daysAgo: 1))
    queue.start(place, entries: episodes.map { PlaybackEntry(episode: $0) }, startingAt: "e1")
    #expect(queue.items.map(\.entry.episode.id) == ["e2", "e3", "e4"])
    #expect(queue.advance())
    queue.start(episodes[3])
    #expect(queue.resumePoint(for: place)?.entry.id == "e2")
    #expect(queue.resume(place))
    var played = ["e2"]
    while queue.advance(), let episode = queue.current?.episode { played.append(episode.id) }
    #expect(played == ["e2", "e3", "e4"])
  }
}
