import Foundation

/// Finds shows and reads their feeds from the watch itself, so it works without the iPhone.
struct WatchCatalog: Sendable {
  /// The largest feed the watch reads, which has less memory than the iPhone.
  private static let feedSizeLimit = 16 * 1_024 * 1_024

  private let http: PodcastHTTPClient
  private let directory: PodcastDirectory

  init() {
    http = PodcastHTTPClient(
      cache: URLCache(memoryCapacity: 0, diskCapacity: 50 * 1_024 * 1_024))
    directory = PodcastDirectory(http: http)
  }

  func search(_ query: String) async throws -> [PodcastShow] {
    let term = PodcastDirectory.searchTerm(query)
    return term.isEmpty ? [] : try await directory.shows(matching: term)
  }

  @concurrent
  func feed(of show: PodcastShow) async throws -> PodcastFeed {
    let response = try await http.fetch(
      URLRequest(url: show.feedURL), limit: Self.feedSizeLimit)
    return try PodcastFeedParser.parse(
      response.data, baseURL: response.http.url ?? show.feedURL, source: show)
  }
}
