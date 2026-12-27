import Foundation
import SwiftData
import Synchronization
import Testing

@testable import Podvelin

/// Accepts feed requests and never answers them.
private final class SilentFeedServer: URLProtocol {
  static let started = Mutex(0)
  static let stopped = Mutex(0)

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() { Self.started.withLock { $0 += 1 } }
  override func stopLoading() { Self.stopped.withLock { $0 += 1 } }

  static func reset() {
    started.withLock { $0 = 0 }
    stopped.withLock { $0 = 0 }
  }

  /// Waits up to two seconds for a condition, as the session starts and stops loads on its
  /// own thread.
  static func wait(until condition: @Sendable () -> Bool) async throws {
    for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
  }
}

/// Answers each feed request with the next of its responses.
private final class FeedServer: URLProtocol {
  struct Answer: Sendable {
    var status = 200
    var etag: String?
    var data = Data()
  }

  static let answers = Mutex<[Answer]>([])
  static let requestedETags = Mutex<[String?]>([])

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    Self.requestedETags.withLock { $0.append(request.value(forHTTPHeaderField: "If-None-Match")) }
    let next = Self.answers.withLock { $0.isEmpty ? nil : $0.removeFirst() }
    guard let next, let url = request.url,
      let response = HTTPURLResponse(
        url: url, statusCode: next.status, httpVersion: nil,
        headerFields: next.etag.map { ["ETag": $0] })
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: next.data)
    client?.urlProtocolDidFinishLoading(self)
  }
}

/// Answers directory searches and feed requests by address, a feed only once it's let.
private final class DirectoryServer: URLProtocol {
  static let answers = Mutex<[String: Data]>([:])

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() { answer() }

  private func answer() {
    nonisolated(unsafe) let server = self
    guard let url = request.url, let data = Self.answers.withLock({ $0[url.path()] }) else {
      DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { server.answer() }
      return
    }
    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }
}

/// Serialized, since the servers are shared.
@MainActor
@Suite(.serialized)
struct PodcastServiceTests {
  private func service(
    in container: ModelContainer, answering answers: [FeedServer.Answer]
  ) -> PodcastService {
    FeedServer.answers.withLock { $0 = answers }
    FeedServer.requestedETags.withLock { $0 = [] }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FeedServer.self]
    return PodcastService(
      container: container, store: CatalogStore(context: container.mainContext),
      configuration: configuration)
  }

  /// Refreshing shows gives what went wrong with those that failed, which the app says in short.
  @Test func failedRefreshesAreReported() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let feed = Fixtures.rss(
      items: [("1", "One", "https://example.com/1.mp3", "Mon, 01 Jun 2026 10:00:00 GMT")])
    let shows = (1...6).map { number in
      PodcastShow(
        id: "s\(number)", title: "Show \(number)", author: "", summary: "",
        feedURL: URL(string: "https://example.com/feed\(number)")!, artworkURL: nil)
    }
    let service = service(
      in: container,
      answering: (1...12).map { .init(status: $0 == 2 || $0 == 6 ? 503 : 200, data: feed) })
    let failures = await service.refresh(shows, force: true)
    #expect(failures.map { $0 as? PodcastServiceError } == [.httpStatus(503), .httpStatus(503)])
    #expect(await service.refresh(shows, force: true).isEmpty)

    #expect(PodvelinModel.refreshIssue([], of: 6) == nil)
    let some = try #require(PodvelinModel.refreshIssue(failures, of: 6))
    #expect(some != PodvelinModel.refreshIssue(failures, of: 2))
    #expect(
      PodvelinModel.refreshIssue(failures + [PodcastServiceError.offline], of: 6)
        == PodcastServiceError.offline.localizedDescription)
  }

  /// Episodes the directory finds are given as each show's feed loads, without waiting for the
  /// slowest, in the directory's order. Searching again gives them at once, in the same order.
  @Test func episodesAreFoundAsFeedsLoad() async throws {
    func record(_ feed: String, _ guid: String) -> [String: Any] {
      [
        "kind": "podcast-episode", "collectionName": feed, "feedUrl": "https://example.com/\(feed)",
        "episodeGuid": guid,
      ]
    }
    func feed(_ guids: [String]) -> Data {
      Fixtures.rss(
        items: guids.map {
          ($0, "Title \($0)", "https://example.com/\($0).mp3", "Mon, 01 Jun 2026 10:00:00 GMT")
        })
    }
    let results = try JSONSerialization.data(withJSONObject: [
      "results": [
        record("slow", "s1"), record("fast", "f2"), record("slow", "s2"), record("fast", "f1"),
      ]
    ])
    DirectoryServer.answers.withLock {
      $0 = ["/search": results, "/fast": feed(["f1", "f2", "f3"])]
    }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [DirectoryServer.self]
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let service = PodcastService(
      container: container, store: CatalogStore(context: container.mainContext),
      configuration: configuration)

    let found = Mutex<[[String]]>([])
    func titles() throws -> [[String]] {
      let episodes = try ModelContext(container).fetch(FetchDescriptor<Episode>())
      return found.withLock { $0 }.map { ids in
        ids.compactMap { id in episodes.first { $0.id == id }?.title }
      }
    }
    async let search: Void = service.searchEpisodes("title") { ids in found.withLock { $0.append(ids) } }
    for _ in 0..<250 where found.withLock({ $0.isEmpty }) {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(try titles() == [["Title f2", "Title f1"]])

    DirectoryServer.answers.withLock { $0["/slow"] = feed(["s1", "s2"]) }
    try await search
    let all = ["Title s1", "Title f2", "Title s2", "Title f1"]
    #expect(try titles() == [["Title f2", "Title f1"], all])

    found.withLock { $0 = [] }
    try await service.searchEpisodes("Title") { ids in found.withLock { $0.append(ids) } }
    #expect(try titles() == [all])
  }

  /// A search reports failed feeds and gives any matches it found. Searching again finds the
  /// episodes of the shows that failed. Once every show has loaded, nothing is requested again.
  @Test func searchingAgainRetriesShowsThatFailed() async throws {
    let results = try JSONSerialization.data(withJSONObject: [
      "results": ["a", "b"].map {
        [
          "kind": "podcast-episode", "collectionName": $0, "feedUrl": "https://example.com/\($0)",
          "episodeGuid": "1",
        ]
      }
    ])
    let directory = FeedServer.Answer(data: results)
    let failure = FeedServer.Answer(status: 503)
    let feed = FeedServer.Answer(
      data: Fixtures.rss(
        items: [("1", "One", "https://example.com/1.mp3", "Mon, 01 Jun 2026 10:00:00 GMT")]))
    let service = service(
      in: try PodvelinStore.makeContainer(inMemory: true),
      answering: [directory, failure, failure, directory, failure, feed, directory, feed])

    let found = Mutex<[String]>([])
    func search() async throws -> Int {
      found.withLock { $0 = [] }
      try await service.searchEpisodes("one") { ids in found.withLock { $0 = ids } }
      return found.withLock { $0.count }
    }
    await #expect(throws: PodcastServiceError.httpStatus(503)) { try await search() }
    #expect(found.withLock { $0.isEmpty })
    await #expect(throws: PodcastServiceError.httpStatus(503)) { try await search() }
    #expect(found.withLock { $0.count } == 1)
    for _ in 0..<2 { #expect(try await search() == 2) }
    #expect(FeedServer.requestedETags.withLock { $0.count } == 8)
  }

  /// An unchanged feed saves nothing, whether the publisher says so or sends it all again, so
  /// refreshing doesn't have whatever is on screen read the store again. It isn't requested
  /// again for a while. A new validator is saved, to be sent next time.
  @Test func unchangedFeedsSaveNothing() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let feed = Fixtures.rss(
      items: [("1", "One", "https://example.com/1.mp3", "Mon, 01 Jun 2026 10:00:00 GMT")])
    let service = service(
      in: container,
      answering: [
        .init(etag: "a", data: feed), .init(status: 304, etag: "a"), .init(status: 304),
        .init(etag: "a", data: feed), .init(status: 304, etag: "b"),
        .init(etag: "b", data: feed + Data("\n".utf8)),
      ])
    let saves = Mutex(0)
    let observer = NotificationCenter.default.addObserver(
      forName: ModelContext.didSave, object: nil, queue: nil
    ) { [weak container] in
      if ($0.object as? ModelContext)?.container === container { saves.withLock { $0 += 1 } }
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    func savesRefreshing(force: Bool = true) async throws -> Int {
      saves.withLock { $0 = 0 }
      _ = try await service.refresh(Self.listing, force: force)
      return saves.withLock { $0 }
    }

    #expect(try await savesRefreshing() > 0)
    #expect(try container.mainContext.fetchCount(FetchDescriptor<Episode>()) == 1)
    for _ in 0..<3 { #expect(try await savesRefreshing() == 0) }
    #expect(try await savesRefreshing(force: false) == 0)
    #expect(try await savesRefreshing() == 1)
    #expect(try await savesRefreshing() == 0)
    #expect(
      FeedServer.requestedETags.withLock { $0 } == [nil, "a", "a", "a", "a", "b"])
  }

  /// A feed found unchanged counts as just read.
  @Test func unchangedFeedsArentRequestedAgainSoon() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let feed = Fixtures.rss(
      items: [("1", "One", "https://example.com/1.mp3", "Mon, 01 Jun 2026 10:00:00 GMT")])
    let service = service(
      in: container, answering: [.init(etag: "a", data: feed), .init(status: 304)])
    let id = try await service.refresh(Self.listing)
    let show = try #require(container.mainContext.first(Show.withID(id)))
    show.fetchedAt = Fixtures.date(daysAgo: 1)
    try container.mainContext.save()

    for _ in 0..<2 { _ = try await service.refresh(Self.listing) }
    #expect(FeedServer.requestedETags.withLock { $0 } == [nil, "a"])
  }

  /// The feed of a show that lists every episode it ever had can be tens of megabytes.
  @Test func largeFeedsLoad() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    var feed = Fixtures.rss(
      items: [("1", "One", "https://example.com/1.mp3", "Mon, 01 Jun 2026 10:00:00 GMT")])
    feed.append(Data(repeating: UInt8(ascii: "\n"), count: 32 * 1_024 * 1_024))
    let service = service(in: container, answering: [.init(data: feed)])
    _ = try await service.refresh(Self.listing)
    #expect(try container.mainContext.fetchCount(FetchDescriptor<Episode>()) == 1)
  }

  private static let listing = PodcastShow(
    id: PodcastURL.digest(Fixtures.feedURL.absoluteString), title: "", author: "", summary: "",
    feedURL: Fixtures.feedURL, artworkURL: nil)

  /// A feed load continues while anyone still waits for it and stops once nobody does, so
  /// nothing is stored for a request that was given up.
  @Test func feedLoadStopsWhenNobodyWaits() async throws {
    SilentFeedServer.reset()
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SilentFeedServer.self]
    let service = PodcastService(
      container: container, store: CatalogStore(context: container.mainContext),
      configuration: configuration)
    let url = URL(string: "https://example.com/silent.xml")!

    let first = Task { try await service.refreshFeed(at: url) }
    let second = Task { try await service.refreshFeed(at: url) }
    try await SilentFeedServer.wait { SilentFeedServer.started.withLock { $0 } > 0 }
    #expect(SilentFeedServer.started.withLock { $0 } == 1)
    first.cancel()
    try await Task.sleep(for: .milliseconds(300))
    #expect(SilentFeedServer.stopped.withLock { $0 } == 0)

    second.cancel()
    await #expect(throws: CancellationError.self) { try await second.value }
    await #expect(throws: CancellationError.self) { try await first.value }
    try await SilentFeedServer.wait { SilentFeedServer.stopped.withLock { $0 } > 0 }
    #expect(SilentFeedServer.stopped.withLock { $0 } == 1)
    #expect(try container.mainContext.fetchCount(FetchDescriptor<Show>()) == 0)
  }
}
