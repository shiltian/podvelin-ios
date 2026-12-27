import AVFoundation
import Foundation
import SwiftData
import Synchronization
import Testing

@testable import Podvelin

/// A publisher's server, which gives parts of an episode's media at `/media.mp3` and redirects
/// there from `/episode.mp3`. Each test has its own, by host.
final class MediaServer: URLProtocol {
  struct State {
    var media = MediaServer.silence(seconds: 60)
    var entityTag = "\"1\""
    var givesParts = true
    var isReachable = true
    /// How requests fail while it isn't reachable.
    var error = URLError.Code.notConnectedToInternet
    var isBusy = false
    /// Loses the connection once, this far into a part.
    var dropsAfter: Int?
    /// Leaves requests without an answer.
    var hangs = false
    /// The path and range of each request it answered.
    var requests: [String] = []
    /// Whether each request may be made in Low Data Mode.
    var allowLowDataMode: [Bool] = []
  }

  static let states = Mutex<[String: State]>([:])

  static func start(_ state: State = State()) -> URL {
    let host = UUID().uuidString.lowercased() + ".example.com"
    states.withLock { $0[host] = state }
    return URL(string: "https://\(host)/episode.mp3")!
  }

  static func update(_ url: URL, _ change: (inout State) -> Void) {
    states.withLock { change(&$0[url.host()!]!) }
  }

  /// The requests since they were last taken.
  static func takeRequests(_ url: URL) -> [String] {
    states.withLock { states in
      defer { states[url.host()!]!.requests = [] }
      return states[url.host()!]!.requests
    }
  }

  static func takeLowDataMode(_ url: URL) -> [Bool] {
    states.withLock { states in
      defer { states[url.host()!]!.allowLowDataMode = [] }
      return states[url.host()!]!.allowLowDataMode
    }
  }

  static var configuration: URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [MediaServer.self]
    return configuration
  }

  /// Silent MPEG-1 Layer III frames at 128 kbit/s.
  static func silence(seconds: Int) -> Data {
    let frame = Data([0xFF, 0xFB, 0x90, 0xC4]) + Data(count: 413)
    return (0..<seconds * 44_100 / 1_152).reduce(into: Data()) { data, _ in data += frame }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    let url = request.url!
    let range = request.value(forHTTPHeaderField: "Range") ?? ""
    let state = Self.states.withLock { states in
      states[url.host()!]!.requests.append("\(url.lastPathComponent) \(range)")
      states[url.host()!]!.allowLowDataMode.append(request.allowsConstrainedNetworkAccess)
      return states[url.host()!]!
    }
    if state.hangs { return }
    guard state.isReachable else {
      client?.urlProtocol(self, didFailWithError: URLError(state.error))
      return
    }
    if url.lastPathComponent == "episode.mp3" {
      let target = url.deletingLastPathComponent().appending(path: "media.mp3")
      var redirected = request
      redirected.url = target
      let response = HTTPURLResponse(
        url: url, statusCode: 302, httpVersion: "HTTP/1.1",
        headerFields: ["Location": target.absoluteString])!
      client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
      return
    }
    if state.isBusy {
      let response = HTTPURLResponse(
        url: url, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    let bounds = range.dropFirst("bytes=".count).split(separator: "-").compactMap { Int($0) }
    let size = state.media.count
    let part = state.givesParts ? bounds[0]..<min(bounds[1] + 1, size) : 0..<size
    var headers = ["Content-Type": "audio/mpeg", "ETag": state.entityTag]
    if state.givesParts {
      headers["Content-Range"] = "bytes \(part.lowerBound)-\(part.upperBound - 1)/\(size)"
    }
    let response = HTTPURLResponse(
      url: url, statusCode: state.givesParts ? 206 : 200, httpVersion: "HTTP/1.1",
      headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if let drop = state.dropsAfter {
      Self.states.withLock { $0[url.host()!]!.dropsAfter = nil }
      client?.urlProtocol(self, didLoad: state.media.subdata(in: part).prefix(drop))
      client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
      return
    }
    client?.urlProtocol(self, didLoad: state.media.subdata(in: part))
    client?.urlProtocolDidFinishLoading(self)
  }
}

@Suite(.timeLimit(.minutes(1)))
struct StreamCacheTests {
  private let directory = URL.temporaryDirectory.appending(path: "Streams-\(UUID().uuidString)")

  /// A cache as it is after a launch.
  private func cache(limit: Int = .max) -> StreamCache {
    StreamCache(directory: directory, limit: limit, configuration: MediaServer.configuration)
  }

  /// Has a player load the whole stream.
  @MainActor private func loadAll(_ stream: StreamCache.Stream) async throws {
    let item = AVPlayerItem(asset: stream.asset)
    let player = AVPlayer(playerItem: item)
    while true {
      try #require(item.status != .failed)
      let loaded = item.loadedTimeRanges.last?.timeRangeValue.end.seconds ?? 0
      if item.status == .readyToPlay, loaded >= item.duration.seconds - 1 { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    player.replaceCurrentItem(with: nil)
  }

  /// Keeps only the start of a stream, so a player has to ask for more.
  @MainActor private func keepStart(of url: URL, bytes: Int = 40_000) async throws {
    let cache = cache()
    let stream = await cache.open(url, listedType: nil)
    try await loadAll(stream)
    await cache.close(stream)
    let name = try #require(FileManager.default.contentsOfDirectory(atPath: directory.path).first)
    let whole = try #require(StreamFile(in: directory.appending(path: name)))
    let start = try whole.map().prefix(bytes)
    let partial = try StreamFile(in: whole.directory, for: whole.record)
    try partial.write(Data(start), at: 0)
    partial.close()
  }

  @MainActor private func play(_ url: URL, in container: ModelContainer) -> PlaybackController {
    let episode = Episode(
      Fixtures.episode("e1", duration: nil, audio: url.absoluteString), show: nil)
    container.mainContext.insert(episode)
    let defaults = UserDefaults(suiteName: "PodvelinTests.\(UUID().uuidString)")!
    let playback = PlaybackController(
      queue: PlaybackQueue(context: container.mainContext),
      preferences: AppPreferences(defaults: defaults), streams: cache())
    playback.play(episode)
    return playback
  }

  private func kept() -> Int {
    (try? FileManager.default.contentsOfDirectory(atPath: directory.path).count) ?? 0
  }

  /// An episode streamed before the app ended plays from what's kept, offline too.
  @Test func streamsOnce() async throws {
    let url = MediaServer.start()
    let first = cache()
    let stream = await first.open(url, listedType: nil)
    #expect(stream.media == .new)
    try await loadAll(stream)
    await first.close(stream)
    #expect(!MediaServer.takeRequests(url).isEmpty)

    MediaServer.update(url) { $0.isReachable = false }
    let again = await cache().open(url, listedType: nil)
    #expect(again.media == .kept)
    try await loadAll(again)
    #expect(MediaServer.takeRequests(url).isEmpty)
  }

  /// Coming back to an episode loads only the rest, from where the redirects led.
  @Test func loadsOnlyTheRest() async throws {
    let url = MediaServer.start()
    let first = cache()
    let stream = await first.open(url, listedType: nil)
    _ = try await stream.asset.load(.duration)
    await first.close(stream)
    let requests = MediaServer.takeRequests(url)
    // Only the first request goes through the redirect.
    #expect(requests.filter { $0.hasPrefix("episode.mp3") }.count == 1)

    let second = cache()
    let rest = await second.open(url, listedType: nil)
    #expect(rest.media == .kept)
    try await loadAll(rest)
    await second.close(rest)
    let restRequests = MediaServer.takeRequests(url)
    #expect(restRequests.allSatisfy { $0.hasPrefix("media.mp3") && !$0.contains("bytes=0-") })
  }

  /// What's kept isn't mixed with media the publisher replaced it with, as with new ads: the
  /// player starts over with the new media.
  @Test @MainActor func replacedMediaLoadsAfresh() async throws {
    let url = MediaServer.start()
    try await keepStart(of: url)
    let longer = MediaServer.silence(seconds: 90)
    MediaServer.update(url) {
      $0.media = longer
      $0.entityTag = "\"2\""
    }

    let container = try PodvelinStore.makeContainer(inMemory: true)
    let playback = play(url, in: container)
    while abs(playback.duration - 90) > 1 {
      try #require(playback.errorMessage == nil)
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(playback.isPlaybackRequested)
    playback.pause()
  }

  /// Moving to a part the publisher has replaced goes there in the new media, not back to where
  /// it played before.
  @Test @MainActor func movingIntoReplacedMediaKeepsTheTime() async throws {
    let url = MediaServer.start()
    // Enough for the player to start without the rest.
    try await keepStart(of: url, bytes: 100_000)
    MediaServer.update(url) { $0.isReachable = false }
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let playback = play(url, in: container)
    while !playback.isPlaying { try await Task.sleep(for: .milliseconds(20)) }

    let longer = MediaServer.silence(seconds: 90)
    MediaServer.update(url) {
      $0.isReachable = true
      $0.media = longer
      $0.entityTag = "\"2\""
    }
    playback.seek(to: 50)
    while abs(playback.duration - 90) > 1 || !playback.isPlaying {
      try #require(playback.errorMessage == nil)
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(playback.position >= 49)
    playback.pause()
  }

  /// Playback that runs out without a connection says so, and goes on by itself from there once
  /// there's one.
  @Test @MainActor func playbackWaitsForAConnection() async throws {
    let url = MediaServer.start()
    // Enough for the player to start without the rest.
    try await keepStart(of: url, bytes: 100_000)
    MediaServer.update(url) { $0.isReachable = false }
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let playback = play(url, in: container)
    playback.publisherPatience = .zero
    while !playback.isWaitingForConnection || playback.position < 5 {
      try await Task.sleep(for: .milliseconds(20))
    }
    let position = playback.position
    try await Task.sleep(for: .seconds(1))
    #expect(playback.isWaitingForConnection && playback.controlState == .waiting)
    #expect(playback.errorMessage == nil && playback.position == position)

    MediaServer.update(url) { $0.isReachable = true }
    while !playback.isPlaying {
      try #require(playback.errorMessage == nil)
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(abs(playback.position - position) < 1 && !playback.isWaitingForConnection)
    playback.pause()
  }

  /// Moving to a part that can't load doesn't play on from before, or count as playing, and plays
  /// from there by itself once there's a connection.
  @Test @MainActor func movingWaitsForAConnection() async throws {
    let url = MediaServer.start()
    try await keepStart(of: url, bytes: 100_000)
    MediaServer.update(url) { $0.isReachable = false }
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let playback = play(url, in: container)
    while !playback.isPlaying { try await Task.sleep(for: .milliseconds(20)) }
    playback.seek(to: 40)
    try await Task.sleep(for: .seconds(1.5))
    // The player gives up on the move after 9 seconds, and can say it plays all along.
    for _ in 0..<110 {
      try #require(playback.isWaitingForConnection && !playback.isPlaying)
      try #require(abs(playback.position - 40) < 0.5)
      try await Task.sleep(for: .milliseconds(100))
    }

    MediaServer.update(url) { $0.isReachable = true }
    while !playback.isPlaying {
      try #require(playback.errorMessage == nil)
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(abs(playback.position - 40) < 2 && !playback.isWaitingForConnection)
    playback.pause()
  }

  /// Without a connection, the episode after one that ends waits for one and then plays by
  /// itself, and stops if that takes too long. One you play yourself fails at once.
  @Test(arguments: [true, false]) @MainActor
  func theNextEpisodeWaitsForAConnection(returns: Bool) async throws {
    var state = MediaServer.State()
    state.isReachable = false
    let url = MediaServer.start(state)
    let file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).mp3")
    try MediaServer.silence(seconds: 2).write(to: file)
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let entries = [("downloaded", file), ("next", url)].map { id, audio in
      let episode = Episode(
        Fixtures.episode(id, duration: nil, audio: url.absoluteString), show: nil)
      container.mainContext.insert(episode)
      return PlaybackEntry(episode: episode)
    }
    let playback = PlaybackController(
      queue: PlaybackQueue(context: container.mainContext),
      preferences: AppPreferences(
        defaults: UserDefaults(suiteName: "PodvelinTests.\(UUID().uuidString)")!),
      streams: cache(), localFile: { $0.id == "downloaded" ? file : nil })
    let playlist = PlaybackContextID.playlist(UUID())

    playback.play(context: playlist, entries: entries, startingAt: "next")
    while playback.controlState != .retry { try await Task.sleep(for: .milliseconds(20)) }

    if !returns { playback.patience = .seconds(6) }
    playback.play(context: playlist, entries: entries, startingAt: "downloaded")
    while !playback.isWaitingForConnection { try await Task.sleep(for: .milliseconds(20)) }
    #expect(playback.isCurrent("next"))
    // It's asked for again and again, and waits all along.
    for _ in 0..<40 {
      try #require(playback.isWaitingForConnection && playback.errorMessage == nil)
      try await Task.sleep(for: .milliseconds(100))
    }
    guard returns else {
      while playback.controlState != .retry { try await Task.sleep(for: .milliseconds(20)) }
      #expect(playback.isCurrent("next") && !playback.isPlaybackRequested)
      return
    }
    MediaServer.update(url) { $0.isReachable = true }
    while !playback.isPlaying {
      try #require(playback.errorMessage == nil)
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(playback.isCurrent("next") && !playback.isWaitingForConnection)
    #expect(playback.position < 2)
    playback.pause()
  }

  /// Playback that waits too long, for a connection or a publisher that doesn't answer, stops where
  /// it ran out, and plays from there only once it's tried again.
  @Test(arguments: [URLError.Code.notConnectedToInternet, .timedOut]) @MainActor
  func playbackStopsWaiting(error: URLError.Code) async throws {
    let url = MediaServer.start()
    try await keepStart(of: url, bytes: 100_000)
    MediaServer.update(url) {
      $0.isReachable = false
      $0.error = error
    }
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let playback = play(url, in: container)
    while !playback.isPlaying { try await Task.sleep(for: .milliseconds(20)) }
    playback.patience = .seconds(2)
    while !playback.isWaitingForConnection { try await Task.sleep(for: .milliseconds(20)) }
    let position = playback.position
    try await Task.sleep(for: .seconds(1))
    #expect(playback.isWaitingForConnection)
    while playback.controlState != .retry { try await Task.sleep(for: .milliseconds(20)) }
    #expect(playback.errorMessage != nil && !playback.isPlaybackRequested)
    #expect(position > 2 && abs(playback.position - position) < 1)

    MediaServer.update(url) { $0.isReachable = true }
    try await Task.sleep(for: .seconds(1))
    #expect(!playback.isPlaying)
    playback.retry()
    while !playback.isPlaying {
      try #require(playback.errorMessage == nil)
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(abs(playback.position - position) < 1)
    playback.pause()
  }

  /// Playback that stops waiting on the way to a part plays from there once it's tried again.
  @Test @MainActor func movesOutlastTheWait() async throws {
    let url = MediaServer.start()
    try await keepStart(of: url, bytes: 100_000)
    MediaServer.update(url) { $0.isReachable = false }
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let playback = play(url, in: container)
    while !playback.isPlaying { try await Task.sleep(for: .milliseconds(20)) }
    playback.patience = .seconds(1)
    playback.seek(to: 40)
    while playback.controlState != .retry { try await Task.sleep(for: .milliseconds(20)) }
    #expect(playback.position == 40)

    MediaServer.update(url) { $0.isReachable = true }
    playback.retry()
    while !playback.isPlaying {
      try #require(playback.errorMessage == nil)
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(abs(playback.position - 40) < 1)
    playback.pause()
  }

  /// Playback that runs out while the publisher answers with errors stops after a while, to be
  /// tried again from what's kept.
  @Test @MainActor func playbackGivesUpOnABusyPublisher() async throws {
    let url = MediaServer.start()
    try await keepStart(of: url)
    MediaServer.update(url) { $0.isBusy = true }
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let playback = play(url, in: container)
    playback.publisherPatience = .milliseconds(500)
    while playback.controlState != .retry {
      #expect(!playback.isWaitingForConnection)
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(playback.errorMessage != nil)
    let name = try #require(FileManager.default.contentsOfDirectory(atPath: directory.path).first)
    #expect(StreamFile(in: directory.appending(path: name)) != nil)

    MediaServer.update(url) { $0.isBusy = false }
    playback.retry()
    while !playback.isPlaying {
      try #require(playback.errorMessage == nil)
      try await Task.sleep(for: .milliseconds(20))
    }
    playback.pause()
  }

  /// The stream that plays next loads before it plays, from where it will start, and then plays
  /// from what's kept. It never takes the place of the one playing.
  @Test(arguments: [0.0, 400.0]) @MainActor func nextStreamLoadsAhead(position: Double)
    async throws
  {
    var state = MediaServer.State()
    state.media = MediaServer.silence(seconds: 600)
    let url = MediaServer.start(state)
    let cache = cache()
    let preloader = StreamPreloader(streams: cache)
    let target = StreamPreloader.Target(source: url, listedType: nil, position: position)
    preloader.load(target)
    await preloader.loading?.value
    #expect(!MediaServer.takeRequests(url).isEmpty)
    preloader.load(target)
    await preloader.loading?.value
    #expect(MediaServer.takeRequests(url).isEmpty)

    MediaServer.update(url) { $0.isReachable = false }
    let stream = await cache.open(url, listedType: nil)
    #expect(stream.media == .kept)
    let item = AVPlayerItem(asset: stream.asset)
    let player = AVPlayer(playerItem: item)
    while item.status != .readyToPlay { try await Task.sleep(for: .milliseconds(10)) }
    await item.seek(to: CMTime(seconds: position, preferredTimescale: 600))
    while !item.isPlaybackLikelyToKeepUp { try await Task.sleep(for: .milliseconds(10)) }
    #expect(await cache.openAhead(url, listedType: nil, onFailure: { _ in }) == nil)
    player.replaceCurrentItem(with: nil)
  }

  /// Loading ahead stops as soon as it's canceled, though the publisher doesn't answer, and can
  /// start again at once.
  @Test @MainActor func loadingAheadStopsWhenCanceled() async throws {
    var state = MediaServer.State()
    state.hangs = true
    let url = MediaServer.start(state)
    let preloader = StreamPreloader(streams: cache())
    let target = StreamPreloader.Target(source: url, listedType: nil, position: 0)
    preloader.load(target)
    while MediaServer.takeRequests(url).isEmpty { try await Task.sleep(for: .milliseconds(20)) }

    let canceled = ContinuousClock.now
    let loading = preloader.loading
    preloader.load(nil)
    MediaServer.update(url) { $0.hangs = false }
    preloader.load(target)
    await loading?.value
    #expect(ContinuousClock.now - canceled < .seconds(2))
    await preloader.loading?.value
    #expect(kept() == 1)
  }

  /// Little of a stream loads before it plays, however fast the publisher gives it, and none in
  /// Low Data Mode.
  @Test(arguments: [0.0, 1_800.0]) @MainActor func streamsLoadLittleAhead(position: Double)
    async throws
  {
    var state = MediaServer.State()
    state.media = MediaServer.silence(seconds: 3_600)
    let url = MediaServer.start(state)
    let cache = cache()
    let preloader = StreamPreloader(streams: cache)
    preloader.load(StreamPreloader.Target(source: url, listedType: nil, position: position))
    await preloader.loading?.value
    let name = try #require(FileManager.default.contentsOfDirectory(atPath: directory.path).first)
    let file = try #require(StreamFile(in: directory.appending(path: name)))
    #expect((1...4_000_000).contains(file.record.parts.reduce(0) { $0 + $1.count }))
    let start = Int(Double(file.record.length) * position / 3_600)
    #expect(try #require(file.part(from: start)).count > 30 * 16_000)
    #expect(MediaServer.takeLowDataMode(url).allSatisfy { !$0 })

    let playing = MediaServer.start()
    try await loadAll(await cache.open(playing, listedType: nil))
    #expect(MediaServer.takeLowDataMode(playing).allSatisfy { $0 })
  }

  /// A stream that can't load ahead is left for when it plays.
  @Test @MainActor func streamsThatFailAheadAreLeft() async throws {
    var state = MediaServer.State()
    state.givesParts = false
    let url = MediaServer.start(state)
    let cache = cache()
    let preloader = StreamPreloader(streams: cache)
    preloader.load(StreamPreloader.Target(source: url, listedType: nil, position: 0))
    await preloader.loading?.value
    #expect(kept() == 0)
    #expect(await cache.open(url, listedType: nil).media == .new)
  }

  /// A server that only gives the whole file can't be kept, so the player loads it itself.
  @Test func wholeFilesAreNotKept() async throws {
    var state = MediaServer.State()
    state.givesParts = false
    let url = MediaServer.start(state)
    let cache = cache()
    let stream = await cache.open(url, listedType: nil)
    await #expect(throws: (any Error).self) { try await stream.asset.load(.duration) }
    #expect(kept() == 0)
    #expect(await cache.closeFailed(stream) == .reopen)
    let again = await cache.open(url, listedType: nil)
    #expect(again.media == .unkept && again.asset.url == url)
    #expect(await cache.closeFailed(again) == .fail)
  }

  /// With no connection, an episode nothing is kept of fails at once rather than waiting, and
  /// is kept when it's played once there is one.
  @Test func unreachableStreamFails() async throws {
    var state = MediaServer.State()
    state.isReachable = false
    let url = MediaServer.start(state)
    let cache = cache()
    let stream = await cache.open(url, listedType: nil)
    await #expect(throws: (any Error).self) { try await stream.asset.load(.duration) }
    #expect(await cache.closeFailed(stream) == .wait)
    #expect(await cache.open(url, listedType: nil).media == .new)
  }

  /// A connection lost during the first response is waited out, as it is later on.
  @Test func firstResponseOutlastsALostConnection() async throws {
    var state = MediaServer.State()
    state.dropsAfter = 1
    let url = MediaServer.start(state)
    let cache = cache()
    let stream = await cache.open(url, listedType: nil)
    #expect(try await stream.asset.load(.duration).seconds > 59)
    await cache.close(stream)
  }

  /// A played episode's stream is removed, though its feed may sign the address anew.
  @Test func playedStreamsAreRemoved() async throws {
    let url = MediaServer.start()
    let cache = cache()
    let stream = await cache.open(url, listedType: nil)
    _ = try await stream.asset.load(.duration)
    #expect(kept() == 1)
    await cache.remove([URL(string: "https://other.example.com/episode.mp3")!])
    #expect(kept() == 1)
    await cache.remove([url.appending(queryItems: [URLQueryItem(name: "token", value: "new")])])
    #expect(kept() == 0)
  }

  /// Beyond the space they may take, the streams used longest ago are removed.
  @Test func oldStreamsMakeRoom() async throws {
    let urls = [MediaServer.start(), MediaServer.start(), MediaServer.start()]
    let cache = cache(limit: 1)
    for url in urls {
      let stream = await cache.open(url, listedType: nil)
      _ = try await stream.asset.load(.duration)
      await cache.close(stream)
    }
    _ = await cache.open(urls[2], listedType: nil)
    #expect(kept() == 1)
    #expect(await cache.open(urls[2], listedType: nil).media == .kept)
  }

  /// A download of an episode that streamed in full loads nothing, and works offline. The stream
  /// stays until the episode is played.
  @Test @MainActor func streamedEpisodesDownloadAtOnce() async throws {
    let url = MediaServer.start()
    let streams = cache()
    let stream = await streams.open(url, listedType: nil)
    try await loadAll(stream)
    _ = MediaServer.takeRequests(url)
    MediaServer.update(url) { $0.isReachable = false }

    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let episode = Episode(Fixtures.episode("e1", audio: url.absoluteString), show: nil)
    context.insert(episode)
    let downloads = DownloadManager(
      context: context, directory: directory.appending(path: "Downloads"),
      streams: streams)
    try downloads.start(episode, pinned: nil)
    while episode.download?.status == .transferring {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(episode.download?.status == .available)
    let file = try #require(downloads.localURL(for: episode))
    #expect(try Data(contentsOf: file) == MediaServer.silence(seconds: 60))
    let partials = directory.appending(path: "Downloads/Partial").path
    #expect(try FileManager.default.contentsOfDirectory(atPath: partials).isEmpty)
    #expect(MediaServer.takeRequests(url).isEmpty)
    #expect(await cache().open(url, listedType: nil).media == .kept)
  }

  /// A stream's copy names what's missing, and takes only that: what fits the rest of the media,
  /// from where it's missing.
  @Test func copiesTakeWhatTheyMiss() async throws {
    let url = MediaServer.start()
    let media = MediaServer.silence(seconds: 60)
    let streams = cache()
    let stream = await streams.open(url, listedType: nil)
    try await loadAll(stream)
    await streams.close(stream)
    let copy = directory.appending(path: "Copies/copy")
    await streams.copy(url, to: copy)
    // A copy short of the middle of the media, as after a skip.
    let whole = try #require(StreamFile(in: copy))
    let partial = try StreamFile(in: copy, for: whole.record)
    try partial.write(Data(media[..<500_000]), at: 0)
    try partial.write(Data(media[900_000...]), at: 900_000)
    #expect(partial.missing == 500_000..<900_000)

    func response(_ range: String, tag: String = "\"1\"", status: Int = 206) -> HTTPURLResponse {
      HTTPURLResponse(
        url: url, statusCode: status, httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "audio/mpeg", "Content-Range": range, "ETag": tag])!
    }
    let size = media.count
    let rest = "bytes 500000-899999/\(size)"
    #expect(partial.isMissingPart(response(rest), size: 400_000))
    #expect(!partial.isMissingPart(response(rest), size: 399_999))
    #expect(!partial.isMissingPart(response(rest, tag: "\"2\""), size: 400_000))
    #expect(!partial.isMissingPart(response(rest, status: 200), size: 400_000))
    #expect(!partial.isMissingPart(response("bytes 600000-999999/\(size)"), size: 400_000))
    #expect(!partial.isMissingPart(response("bytes 500000-899999/\(size + 1)"), size: 400_000))

    let file = directory.appending(path: "rest")
    try media[500_000..<800_000].write(to: file)
    #expect(throws: (any Error).self) { try partial.fill(from: file) }
    try media[500_000..<900_000].write(to: file)
    try partial.fill(from: file)
    #expect(partial.isComplete && partial.missing == nil)
    partial.close()
    #expect(try Data(contentsOf: partial.mediaURL) == media)
  }

  /// Hardly anything kept isn't worth asking for the rest in parts.
  @Test func smallStreamsArentCopied() async throws {
    let url = MediaServer.start()
    let streams = cache()
    #expect(!streams.mayKeep(url))
    let stream = await streams.open(url, listedType: nil)
    _ = try await stream.asset.load(.duration)
    await streams.close(stream)
    #expect(streams.mayKeep(url))
    let name = try #require(FileManager.default.contentsOfDirectory(atPath: directory.path).first)
    let whole = try #require(StreamFile(in: directory.appending(path: name)))
    let partial = try StreamFile(in: whole.directory, for: whole.record)
    try partial.write(Data(count: 100_000), at: 0)
    partial.close()
    let copy = directory.appending(path: "Copies/copy")
    await streams.copy(url, to: copy)
    #expect(!FileManager.default.fileExists(atPath: copy.path))
  }

  /// Media is told apart by when it changed, unless its server says that's whenever it's asked.
  @Test func mediaIsToldApart() throws {
    let url = URL(string: "https://example.com/media.mp3")!
    func record(sent: String, modified: String) throws -> StreamFile.Record {
      let response = HTTPURLResponse(
        url: url, statusCode: 206, httpVersion: "HTTP/1.1",
        headerFields: [
          "Content-Type": "audio/mpeg", "Content-Range": "bytes 0-9/100", "Date": sent,
          "Last-Modified": modified,
        ])!
      return try #require(StreamFile.Record(response, from: url, listedType: nil))
    }
    let now = "Mon, 07 Dec 2026 17:34:43 GMT"
    let old = try record(sent: now, modified: "Sun, 06 Dec 2026 10:00:00 GMT")
    let replaced = try record(sent: now, modified: "Sun, 06 Dec 2026 11:00:00 GMT")
    #expect(old.validator == "Sun, 06 Dec 2026 10:00:00 GMT" && !replaced.isSameMedia(as: old))

    let first = try record(
      sent: "Mon, 07 Dec 2026 17:34:42 GMT", modified: "Mon, 07 Dec 2026 17:34:41 GMT")
    let second = try record(sent: now, modified: now)
    #expect(first.validator == nil && second.isSameMedia(as: first))
  }

  /// A file's kept parts and gaps, which last once saved.
  @Test func fileKeepsParts() throws {
    let url = URL(string: "https://example.com/media.mp3")!
    let response = HTTPURLResponse(
      url: url, statusCode: 206, httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "audio/mpeg", "Content-Range": "bytes 0-9/100"])!
    let record = try #require(StreamFile.Record(response, from: url, listedType: nil))
    #expect(record.length == 100 && record.fileExtension == "mp3")
    let file = try StreamFile(in: directory, for: record)
    try file.write(Data(repeating: 1, count: 10), at: 0)
    try file.write(Data(repeating: 2, count: 20), at: 50)
    #expect(file.part(from: 4) == 4..<10 && file.part(from: 10) == nil)
    #expect(file.gapEnd(from: 10) == 50 && file.gapEnd(from: 70) == 100)
    file.close()

    let reopened = try #require(StreamFile(in: directory))
    #expect(reopened.part(from: 55) == 55..<70 && !reopened.isComplete)
    #expect(try reopened.map()[55..<70] == Data(repeating: 2, count: 15))
    try reopened.write(Data(count: 40), at: 10)
    try reopened.write(Data(count: 30), at: 70)
    #expect(reopened.isComplete)
    // The system can remove the media when storage is low.
    reopened.close()
    try FileManager.default.removeItem(at: reopened.mediaURL)
    #expect(StreamFile(in: directory) == nil)
  }
}
