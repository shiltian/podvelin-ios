import Foundation
import SwiftData
import Testing

@testable import Podvelin

/// The watch shows the iPhone's lists with what you listened to on it since.
struct WatchShelfTests {
  private static func date(_ minutes: Double) -> Date {
    Date(timeIntervalSinceReferenceDate: minutes * 60)
  }

  private static func episode(_ id: String, at position: Double = 0, listened: Double? = nil)
    -> WatchEpisode
  {
    WatchEpisode(
      id: id, title: id, showTitle: "Show", audioURL: Fixtures.feedURL, audioMediaType: nil,
      artworkURL: nil, publishedAt: nil, duration: 3_600, rate: 1, position: position,
      listenedAt: listened.map(date))
  }

  private static func listening(
    to id: String, at position: Double, finished: Bool = false, on minute: Double
  ) -> WatchListening {
    WatchListening(
      episodeID: id, position: position, duration: 3_600, isFinished: finished, date: date(minute))
  }

  private static func shelf() -> WatchShelf {
    var shelf = WatchShelf()
    shelf.receive(
      WatchLibrary(
        continuePlaying: [episode("a", at: 100, listened: 10)],
        upNext: [episode("b"), episode("c")]))
    return shelf
  }

  @Test func startingAQueuedEpisodeMovesItToContinuePlaying() {
    var shelf = Self.shelf()
    shelf.record(Self.listening(to: "b", at: 60, on: 20))
    #expect(shelf.continuePlaying.map(\.id) == ["b", "a"])
    #expect(shelf.continuePlaying.first?.position == 60)
    #expect(shelf.upNext.map(\.id) == ["c"])
  }

  @Test func finishingGoesOnToTheQueue() {
    var shelf = Self.shelf()
    shelf.record(Self.listening(to: "a", at: 0, finished: true, on: 20))
    #expect(shelf.continuePlaying.isEmpty)
    #expect(shelf.next(after: "a", where: { _ in true })?.id == "b")
    #expect(shelf.next(after: "a", where: { $0.id == "c" })?.id == "c")
    #expect(shelf.next(after: "a", where: { _ in false }) == nil)
  }

  /// Lists the iPhone sent before it heard from the watch don't undo what you listened to, and
  /// aren't taken as its answer.
  @Test func listeningStaysUntilTheiPhoneHasIt() {
    var shelf = Self.shelf()
    let library = shelf.library
    shelf.record(Self.listening(to: "a", at: 900, on: 20))
    shelf.receive(library)
    #expect(shelf.continuePlaying.first?.position == 900)
    #expect(shelf.listening.count == 1)

    // An episode the iPhone no longer lists is still reported.
    var other = WatchLibrary(upNext: [Self.episode("c")])
    shelf.receive(other)
    #expect(shelf.listening.count == 1)

    other.receivedThrough = Self.date(20)
    shelf.receive(other)
    #expect(shelf.listening.isEmpty)
  }

  @Test func newerListeningOnTheiPhoneWins() {
    var shelf = Self.shelf()
    shelf.record(Self.listening(to: "a", at: 900, on: 20))
    shelf.receive(WatchLibrary(continuePlaying: [Self.episode("a", at: 1_500, listened: 30)]))
    #expect(shelf.continuePlaying.first?.position == 1_500)
  }

  /// Home starts with what you're in the middle of, and drops new episodes you start or finish.
  @Test func homeFollowsWhatYouDoOnTheWatch() {
    var shelf = WatchShelf()
    shelf.receive(
      WatchLibrary(
        continuePlaying: [Self.episode("a", at: 100, listened: 10)],
        newEpisodes: [Self.episode("n1"), Self.episode("n2")], latest: [Self.episode("n1")]))
    #expect(shelf.home.map(\.id) == ["a", "n1", "n2"])
    shelf.record(Self.listening(to: "n1", at: 0, finished: true, on: 20))
    #expect(shelf.home.map(\.id) == ["a", "n2"])
    #expect(shelf.latest.first?.isPlayed == true)
  }

  @Test func savingShowsAtOnceAndStaysUntilTheiPhoneHasIt() {
    var shelf = Self.shelf()
    shelf.setSaved(true, Self.episode("b"), on: Self.date(20))
    #expect(shelf.saved.map(\.id) == ["b"] && shelf.upNext.first?.isSaved == true)
    shelf.setSaved(false, Self.episode("b"), on: Self.date(21))
    #expect(shelf.saved.isEmpty && shelf.report.saves.count == 1)
    shelf.receive(WatchLibrary(receivedThrough: Self.date(21)))
    #expect(shelf.report.isEmpty)
  }

  /// A download you remove doesn't start again by itself.
  @Test func aRemovedDownloadStaysRemoved() {
    var shelf = Self.shelf()
    shelf.removeDownload(of: Self.episode("b"))
    #expect(shelf.automaticDownloads.map(\.id) == ["a", "c"])
    shelf.keep(Self.episode("b"))
    #expect(shelf.automaticDownloads.map(\.id) == ["a", "b", "c"])
  }
}

/// The iPhone takes in what you listened to on the watch.
@MainActor
struct WatchLinkTests {
  /// The player goes on following its episode for a moment after a test ends, and reading one
  /// whose store is gone stops the process.
  private static var containers: [ModelContainer] = []

  private let episodes: [Episode]
  private let playback: PlaybackController
  private let link: WatchLink
  private let defaults: UserDefaults
  private let start = Date.now.addingTimeInterval(-3_600)
  private var place: PlaybackContextID { .show(Fixtures.show.id) }

  /// A show at the second minute of its first episode, with another episode queued.
  init() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    Self.containers.append(container)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    episodes = ["e1", "e2", "queued"].map { id in
      let episode = Episode(Fixtures.episode(id, published: .now), show: show)
      context.insert(episode)
      return episode
    }
    let queue = PlaybackQueue(context: context)
    queue.start(
      .show(show.id), entries: episodes.prefix(2).map { PlaybackEntry(episode: $0) },
      startingAt: "e1", position: 0, now: start)
    queue.checkpoint(120, duration: 3_600, now: start)
    _ = queue.enqueue(episodes[2], first: true)
    let defaults = UserDefaults(suiteName: "PodvelinTests.\(UUID().uuidString)")!
    playback = PlaybackController(queue: queue, preferences: AppPreferences(defaults: defaults))
    let newEpisodes = EpisodeList(context: context) { try EpisodeList.newEpisodes(in: $0) }
    self.defaults = defaults
    link = WatchLink(
      playback: playback, newEpisodes: newEpisodes, context: context, defaults: defaults)
    link.onToggleSave = { $0.savedAt = $0.isSaved ? nil : .now }
  }

  private func listening(
    to id: String, at position: Double, finished: Bool = false, after minutes: Double
  ) -> WatchListening {
    WatchListening(
      episodeID: id, position: position, duration: 3_600, isFinished: finished,
      date: start.addingTimeInterval(minutes * 60))
  }

  @Test func listsWhatsInProgressAndTheQueue() {
    #expect(link.library.continuePlaying.map(\.id) == ["e1"])
    #expect(link.library.continuePlaying.first?.position == 120)
    #expect(link.library.upNext.map(\.id) == ["queued", "e2"])
  }

  /// The show's place, the episode, and the player all move to where you got to.
  @Test func takesInANewerPosition() async {
    await link.receive(WatchReport(listening: [listening(to: "e1", at: 900, after: 10)]))
    #expect(episodes[0].progress == 900)
    #expect(playback.position == 900)
    #expect(playback.queue.resumePoint(for: place)?.position == 900)
    #expect(link.library.continuePlaying.first?.position == 900)
    #expect(link.library.receivedThrough == start.addingTimeInterval(600))
  }

  @Test func keepsANewerPositionOfItsOwn() async {
    await link.receive(WatchReport(listening: [listening(to: "e1", at: 900, after: -10)]))
    await link.receive(WatchReport(listening: [listening(to: "e1", at: 0, finished: true, after: -5)]))
    #expect(episodes[0].progress == 120 && !episodes[0].isPlayed)
    #expect(playback.position == 120)
    // It's still taken in, so the watch stops sending it.
    #expect(link.library.receivedThrough != nil)
  }

  /// An episode finished on the watch is played here, and the player and queue go on from it.
  @Test func goesOnAfterFinishedEpisodes() async {
    await link.receive(WatchReport(listening: [
      listening(to: "queued", at: 0, finished: true, after: 20),
      listening(to: "e1", at: 0, finished: true, after: 10),
    ]))
    #expect(episodes[0].isPlayed && episodes[2].isPlayed)
    #expect(playback.currentEpisode?.id == "e2")
    #expect(!playback.isPlaybackRequested)
    #expect(link.library.upNext.isEmpty)
  }

  /// The system can deliver the same message again, as at each launch.
  @Test func takingInTheSameAgainChangesNothing() async {
    let finished = listening(to: "e1", at: 0, finished: true, after: 10)
    await link.receive(WatchReport(listening: [finished]))
    playback.queue.start(episodes[0], position: 30)
    playback.queue.checkpoint(40, duration: 3_600)
    await link.receive(WatchReport(listening: [finished]))
    #expect(!episodes[0].isPlayed && episodes[0].progress == 40)
  }

  /// A save is taken in once, so it doesn't undo what you do here after it.
  @Test func takesInASaveOnce() async {
    let save = WatchSave(episodeID: "e2", isSaved: true, date: start.addingTimeInterval(60))
    await link.receive(WatchReport(saves: [save]))
    #expect(episodes[1].isSaved)
    episodes[1].savedAt = nil
    await link.receive(WatchReport(saves: [save]))
    #expect(!episodes[1].isSaved)
  }

  /// The system delivers the watch's last message again at each launch.
  @Test func aLaunchDoesntTakeInTheSameSaveAgain() async {
    let save = WatchSave(episodeID: "e2", isSaved: true, date: start.addingTimeInterval(60))
    await link.receive(WatchReport(saves: [save]))
    #expect(WatchLink(
      playback: playback, newEpisodes: EpisodeList(context: Self.containers.last!.mainContext),
      context: Self.containers.last!.mainContext, defaults: defaults
    ).receivedThrough == save.date)
  }

  /// What you did with an episode the iPhone doesn't know waits until its show loads.
  @Test func loadsTheShowOfAnUnknownEpisode() async {
    let context = Self.containers.last!.mainContext
    let other = Fixtures.show
    var isOnline = false
    link.onLoadShow = { _ in
      guard isOnline else { throw PodcastServiceError.offline }
      context.insert(Episode(Fixtures.episode("found", published: .now), show: nil))
    }
    var report = WatchReport(
      listening: [listening(to: "e1", at: 900, after: 10), listening(to: "found", at: 300, after: 5)],
      saves: [WatchSave(episodeID: "e2", isSaved: true, date: start.addingTimeInterval(60))])
    report.shows = ["found": other]
    await link.receive(report)
    #expect(link.receivedThrough == nil && episodes[0].progress == 900 && episodes[1].isSaved)
    episodes[1].savedAt = nil
    isOnline = true
    await link.receive(report)
    #expect(link.receivedThrough == start.addingTimeInterval(600))
    #expect(playback.queue.episode(id: "found")?.progress == 300)
    #expect(!episodes[1].isSaved)
  }

  /// Lists too long for one message lose the ends of the longest, not what's in progress.
  @Test func aLongLibraryIsCutToFitAMessage() throws {
    func episodes(_ count: Int) -> [WatchEpisode] {
      (0..<count).map { _ in
        let unique = (0..<60).map { _ in UUID().uuidString }.joined()
        return WatchEpisode(
          id: unique, title: unique, showTitle: unique,
          audioURL: URL(string: "https://example.com/" + unique)!, audioMediaType: "audio/mpeg",
          artworkURL: nil, publishedAt: .now, duration: 3_600, rate: 1, position: 1_234.5678,
          listenedAt: .now)
      }
    }
    let library = WatchLibrary(
      continuePlaying: episodes(5), upNext: episodes(10), newEpisodes: episodes(20),
      latest: episodes(20), saved: episodes(20), receivedThrough: .now)
    let fitted = try library.fitted()
    let data = try WatchMessage.encode(fitted)
    #expect(data.count <= WatchMessage.limit)
    #expect(fitted.continuePlaying == library.continuePlaying)
    #expect(fitted.latest.count < 20 && fitted.latest.first == library.latest.first)
    #expect(try WatchMessage.decode(WatchLibrary.self, from: data).upNext.count == fitted.upNext.count)
  }
}
