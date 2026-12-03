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

@MainActor
struct PodcastServiceTests {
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
