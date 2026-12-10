import Foundation
import SwiftData

/// Finds shows in Apple's public directory and loads publisher feeds into the store.
actor PodcastService {
  /// A feed fetched within this interval is reused instead of requested again.
  private static let feedLifetime: TimeInterval = 600
  /// The largest feed that's read. The feeds of daily shows that list every episode reach 30 MB.
  private static let feedSizeLimit = 64 * 1_024 * 1_024
  private static let refreshConcurrency = 4

  private let http: PodcastHTTPClient
  private let background: BackgroundCatalog
  private let store: CatalogStore
  private let storefront: String
  /// When feeds were last found unchanged. It isn't stored: a save for every followed show would
  /// have whatever is on screen read its shows again as often.
  private var unchangedAt: [String: Date] = [:]
  private var searchResults = ExpiringCache<[PodcastShow]>(lifetime: 600, capacity: 32)
  private var episodeSearchResults = ExpiringCache<[String]>(lifetime: 300, capacity: 16)
  /// Feed loads, shared by everyone asking for the same show. One stops once none of them
  /// waits for it any longer, as when a sheet closes or background time runs out.
  private let feedLoads = SharedLoads<String, String>()

  init(
    container: ModelContainer, store: CatalogStore, storefront: String? = nil,
    configuration: URLSessionConfiguration = .ephemeral
  ) {
    http = PodcastHTTPClient(configuration: configuration)
    background = store.background
    self.store = store
    let code = (storefront ?? Locale.current.region?.identifier ?? "US").uppercased()
    self.storefront =
      code.utf8.count == 2 && code.utf8.allSatisfy { (65...90).contains($0) } ? code : "US"
  }

  func search(_ query: String) async throws -> [PodcastShow] {
    let term = Self.searchTerm(query)
    guard !term.isEmpty else { return [] }
    let key = term.lowercased()
    if let shows = searchResults[key] { return await resolved(shows) }
    let response = try await searchDirectory([
      URLQueryItem(name: "term", value: term), URLQueryItem(name: "entity", value: "podcast"),
      URLQueryItem(name: "limit", value: "35"),
    ])
    let shows = response.results.compactMap { $0.kind == "podcast" ? $0.show : nil }
    searchResults[key] = shows
    return await resolved(shows)
  }

  /// Stores a show opened from search or an address so it can be shown before its feed
  /// loads. Returns the stored identifier.
  func open(_ show: PodcastShow) async throws -> String {
    try await store.open(show)
  }

  /// Loads a show's feed into the store unless it was fetched recently.
  @discardableResult
  func refresh(_ show: PodcastShow, force: Bool = false) async throws -> String {
    let resolved = await background.resolved(show)
    if !force, let fetchedAt = await background.validators(for: resolved.id)?.fetchedAt,
      max(fetchedAt, unchangedAt[resolved.id] ?? fetchedAt).timeIntervalSinceNow
        > -Self.feedLifetime
    {
      return resolved.id
    }
    return try await feedLoads.value(for: resolved.id) { try await self.fetchFeed(resolved) }
  }

  /// Opens a publisher feed by address. Returns the stored show identifier.
  func refreshFeed(at url: URL) async throws -> String {
    guard let url = PodcastURL.https(url.absoluteString, upgradingHTTP: false) else {
      throw PodcastServiceError.invalidURL
    }
    let show = PodcastShow(
      id: PodcastURL.digest(url.absoluteString), title: "", author: "", summary: "", feedURL: url,
      artworkURL: nil)
    return try await refresh(show, force: true)
  }

  /// Refreshes several shows a few at a time. A show that fails keeps its stored episodes.
  /// Returns the error of each that failed.
  func refresh(_ shows: [PodcastShow], force: Bool) async -> [any Error] {
    let failures = await withTaskGroup(of: (any Error)?.self) { group in
      var failures: [any Error] = []
      for (index, show) in shows.enumerated() {
        if index >= Self.refreshConcurrency, let failure = await group.next() ?? nil {
          failures.append(failure)
        }
        guard !Task.isCancelled else { break }
        group.addTask {
          do {
            try await self.refresh(show, force: force)
            return nil
          } catch {
            return error
          }
        }
      }
      for await case let failure? in group { failures.append(failure) }
      return failures
    }
    try? await store.prune()
    return failures
  }

  /// Searches the directory for episodes and loads their shows so the results can be
  /// played. As each show loads, it gives the identifiers of all the matching stored episodes
  /// so far, the most relevant first. It fails when it finds none and a show couldn't be loaded,
  /// which may have some.
  func searchEpisodes(_ query: String, found: @Sendable ([String]) -> Void) async throws {
    let term = Self.searchTerm(query)
    guard !term.isEmpty else { return }
    let key = term.lowercased()
    if let ids = episodeSearchResults[key] { return found(ids) }
    let response = try await searchDirectory([
      URLQueryItem(name: "term", value: term),
      URLQueryItem(name: "entity", value: "podcastEpisode"),
      URLQueryItem(name: "limit", value: "18"),
    ])
    var candidates: [String: (show: PodcastShow, records: [Int: DirectoryRecord])] = [:]
    for (rank, record) in response.results.enumerated() where record.kind == "podcast-episode" {
      guard let show = record.show else { continue }
      let id = await background.identifier(for: show)
      guard candidates[id] != nil || candidates.count < 4 else { continue }
      candidates[id, default: (show, [:])].records[rank] = record
    }
    let (ids, failure) = await withTaskGroup(
      of: Result<[Int: String], any Error>.self
    ) { group in
      for (show, records) in candidates.values {
        group.addTask {
          do {
            return .success(try await self.episodes(of: show, listedAs: records))
          } catch {
            return .failure(error)
          }
        }
      }
      var ranked: [Int: String] = [:]
      var ids: [String] = []
      var failure: (any Error)?
      for await result in group where !Task.isCancelled {
        switch result {
        case .success(let matches):
          guard !matches.isEmpty else { continue }
          ranked.merge(matches) { known, _ in known }
          var seen = Set<String>()
          ids = ranked.sorted { $0.key < $1.key }.map(\.value).filter { seen.insert($0).inserted }
          found(ids)
        case .failure(let error):
          failure = error
        }
      }
      return (ids, failure)
    }
    try Task.checkCancellation()
    if let failure {
      // Nothing is kept, so searching again asks for the shows that failed again.
      if ids.isEmpty { throw failure }
    } else {
      episodeSearchResults[key] = ids
    }
  }

  /// Loads a show, and gives its stored episodes that the directory lists, by their rank there.
  private func episodes(
    of show: PodcastShow, listedAs records: [Int: DirectoryRecord]
  ) async throws -> [Int: String] {
    let id = try await refresh(show)
    let episodes = await background.archive(of: id).episodes
    return records.compactMapValues { $0.match(in: episodes)?.id }
  }

  private func resolved(_ shows: [PodcastShow]) async -> [PodcastShow] {
    var seen = Set<String>()
    var result: [PodcastShow] = []
    for show in shows {
      let known = await background.resolved(show)
      if seen.insert(known.id).inserted { result.append(known) }
    }
    return result
  }

  private func fetchFeed(_ show: PodcastShow) async throws -> String {
    guard let url = PodcastURL.https(show.feedURL.absoluteString) else {
      throw PodcastServiceError.invalidURL
    }
    let validators = await background.validators(for: show.id)
    var request = URLRequest(url: url)
    request.setValue(
      "application/rss+xml, application/atom+xml, application/xml, text/xml, */*;q=0.3",
      forHTTPHeaderField: "Accept")
    if validators?.fetchedAt != nil {
      request.setValue(validators?.etag, forHTTPHeaderField: "If-None-Match")
      request.setValue(validators?.lastModified, forHTTPHeaderField: "If-Modified-Since")
    }
    let response = try await http.fetch(request, limit: Self.feedSizeLimit)
    try Task.checkCancellation()
    let canonical = response.canonicalURL
    let etag = response.http.value(forHTTPHeaderField: "ETag")
    let lastModified = response.http.value(forHTTPHeaderField: "Last-Modified")
    if response.http.statusCode == 304, let validators, validators.fetchedAt != nil {
      if canonical == show.feedURL, etag ?? validators.etag == validators.etag,
        lastModified ?? validators.lastModified == validators.lastModified
      {
        unchangedAt[show.id] = .now
      } else {
        try await store.recordValidation(
          for: show.id, at: .now, etag: etag, lastModified: lastModified, address: canonical)
      }
      return show.id
    }
    let validation = FeedValidation(
      fetchedAt: .now, etag: etag, lastModified: lastModified, requestedURL: url)
    var id = await background.identifier(for: show, resolvedURL: canonical)
    // Another address of the same feed can store it first. The feed then joins that show,
    // compared with its episodes.
    for _ in 0..<2 {
      let basis = PodcastShow(
        id: id, title: show.title, author: show.author, summary: show.summary,
        feedURL: canonical, artworkURL: show.artworkURL, websiteURL: show.websiteURL,
        directoryID: show.directoryID, isSerial: show.isSerial)
      let update = try await Self.update(
        parsing: response.data, baseURL: response.http.url ?? canonical, source: basis,
        archive: await background.archive(of: id), validation: validation)
      try Task.checkCancellation()
      if await background.holds(update) {
        unchangedAt[id] = .now
        break
      }
      guard let owner = try await store.apply(update) else { break }
      id = owner
    }
    return id
  }

  /// Parses a feed and compares it with the stored episodes, off the main thread.
  @concurrent
  private static func update(
    parsing data: Data, baseURL: URL, source: PodcastShow, archive: EpisodeArchive,
    validation: FeedValidation
  ) async throws -> FeedUpdate {
    let feed = try PodcastFeedParser.parse(
      data, baseURL: baseURL, source: source, referenced: archive.episodes)
    return FeedUpdate(feed, comparedWith: archive, validation: validation)
  }

  private func searchDirectory(_ parameters: [URLQueryItem]) async throws -> DirectoryResponse {
    var components = URLComponents()
    components.scheme = "https"
    components.host = "itunes.apple.com"
    components.path = "/search"
    components.queryItems =
      parameters + [
        URLQueryItem(name: "media", value: "podcast"),
        URLQueryItem(name: "country", value: storefront),
      ]
    components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(
      of: "+", with: "%2B")
    guard let url = components.url else { throw PodcastServiceError.invalidURL }
    var request = URLRequest(url: url)
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let response = try await http.fetch(request, limit: 2 * 1_024 * 1_024)
    do {
      return try JSONDecoder().decode(DirectoryResponse.self, from: response.data)
    } catch {
      throw PodcastServiceError.unexpectedDirectoryResponse
    }
  }

  private static func searchTerm(_ query: String) -> String {
    String(query.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(160))
  }
}

enum PodcastServiceError: LocalizedError, Equatable {
  case invalidURL
  case invalidFeed
  case feedTooLarge
  case responseTooLarge
  case offline
  case unavailable
  case httpStatus(Int)
  case unexpectedDirectoryResponse

  /// Whether the server couldn't be reached or couldn't answer for now.
  var isUnreachable: Bool {
    switch self {
    case .offline, .unavailable: true
    case .httpStatus(let status): (500...599).contains(status)
    default: false
    }
  }

  var errorDescription: String? {
    switch self {
    case .invalidURL: "Enter a public HTTPS podcast feed URL."
    case .invalidFeed: "This address didn’t return a valid podcast feed."
    case .feedTooLarge: "The publisher feed is too large to load."
    case .responseTooLarge: "The publisher’s file is too large to load."
    case .offline: "You’re offline. Connect to the internet and try again."
    case .unavailable: "The server couldn’t be reached. Try again in a moment."
    case .httpStatus(401), .httpStatus(403): "This address requires access from the publisher."
    case .httpStatus(404), .httpStatus(410): "The publisher couldn’t find this address."
    case .httpStatus(429): "The server is receiving too many requests. Try again shortly."
    case .httpStatus: "The server couldn’t complete the request. Try again shortly."
    case .unexpectedDirectoryResponse: "The podcast directory returned an unexpected response."
    }
  }
}

/// Results kept for a while, up to a number of them. A full cache gives up the one that
/// expires first.
private struct ExpiringCache<Value> {
  let lifetime: TimeInterval
  let capacity: Int
  private var entries: [String: (value: Value, expires: Date)] = [:]

  init(lifetime: TimeInterval, capacity: Int) {
    self.lifetime = lifetime
    self.capacity = capacity
  }

  subscript(key: String) -> Value? {
    get {
      guard let entry = entries[key], entry.expires > .now else { return nil }
      return entry.value
    }
    set {
      guard let newValue else {
        entries.removeValue(forKey: key)
        return
      }
      if entries[key] == nil, entries.count >= capacity,
        let first = entries.min(by: { $0.value.expires < $1.value.expires })
      {
        entries.removeValue(forKey: first.key)
      }
      entries[key] = (newValue, .now.addingTimeInterval(lifetime))
    }
  }
}

private struct DirectoryResponse: Decodable {
  let results: [DirectoryRecord]
}

private struct DirectoryRecord: Decodable {
  let kind: String?
  let collectionId: Int?
  let trackId: Int?
  let collectionName: String?
  let trackName: String?
  let artistName: String?
  let feedUrl: String?
  let episodeGuid: String?
  let episodeUrl: String?
  let artworkUrl600: String?
  let artworkUrl100: String?

  var show: PodcastShow? {
    guard let url = PodcastURL.https(feedUrl), let title = collectionName ?? trackName else {
      return nil
    }
    // Episode results carry episode artwork; the show's own artwork comes from its feed.
    let artwork = kind == "podcast" ? PodcastURL.https(artworkUrl600 ?? artworkUrl100) : nil
    return PodcastShow(
      id: PodcastURL.digest(url.absoluteString), title: title, author: artistName ?? "",
      summary: "", feedURL: url, artworkURL: artwork, directoryID: collectionId ?? trackId)
  }

  func match(in episodes: [PodcastEpisode]) -> PodcastEpisode? {
    if let url = PodcastURL.https(episodeUrl),
      let episode = episodes.first(where: { $0.audioURL == url })
    {
      return episode
    }
    if let guid = episodeGuid, !guid.isEmpty {
      let identity = PodcastEpisode.publisherIdentity(guid: guid, mediaURL: nil)
      let matches = episodes.filter { $0.publisherIdentity == identity }
      if matches.count == 1 { return matches[0] }
    }
    return nil
  }
}
