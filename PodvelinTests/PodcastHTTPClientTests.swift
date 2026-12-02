import Foundation
import Synchronization
import Testing

@testable import Podvelin

/// A server that can't be reached. A request that may only use the cache is answered from
/// `cache`, as the system's HTTP loading does.
private final class UnreachableServer: URLProtocol {
  nonisolated(unsafe) static var cache: URLCache?
  static let attempts = Mutex(0)

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    if request.cachePolicy == .returnCacheDataDontLoad,
      let cached = Self.cache?.cachedResponse(for: request)
    {
      client?.urlProtocol(self, didReceive: cached.response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: cached.data)
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    Self.attempts.withLock { $0 += 1 }
    client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
  }

  override func stopLoading() {}
}

struct PodcastHTTPClientTests {
  /// When the server can't be reached, a client with a cache answers from it however old
  /// the copy, and one without a cache reports the failure.
  @Test func unreachableServerIsAnsweredFromTheCache() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = URLCache(memoryCapacity: 1_024 * 1_024, diskCapacity: 0, directory: directory)
    UnreachableServer.cache = cache
    let url = URL(string: "https://example.com/transcript.vtt")!
    let stale = HTTPURLResponse(
      url: url, statusCode: 200, httpVersion: "HTTP/1.1",
      headerFields: ["Cache-Control": "max-age=0", "Content-Type": "text/vtt"])!
    cache.storeCachedResponse(
      CachedURLResponse(response: stale, data: Data("WEBVTT".utf8)), for: URLRequest(url: url))

    func configuration() -> URLSessionConfiguration {
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [UnreachableServer.self]
      return configuration
    }
    let cached = PodcastHTTPClient(configuration: configuration(), cache: cache)
    let response = try await cached.fetch(URLRequest(url: url), limit: 1_024)
    #expect(String(decoding: response.data, as: UTF8.self) == "WEBVTT")

    let uncached = PodcastHTTPClient(configuration: configuration())
    await #expect(throws: PodcastServiceError.unavailable) {
      try await uncached.fetch(URLRequest(url: url), limit: 1_024)
    }
    #expect(UnreachableServer.attempts.withLock { $0 } == 2)
  }

  @Test func onlyPublicHTTPSIsRequested() async {
    let client = PodcastHTTPClient()
    for address in ["http://example.com/feed", "https://user:secret@example.com/feed"] {
      await #expect(throws: PodcastServiceError.invalidURL) {
        try await client.fetch(URLRequest(url: URL(string: address)!), limit: 1_024)
      }
    }
  }
}
