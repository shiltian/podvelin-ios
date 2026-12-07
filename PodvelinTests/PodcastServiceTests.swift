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
