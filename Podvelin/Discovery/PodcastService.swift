import Foundation

struct CatalogFeed: Sendable {
  let feed: PodcastFeed
  let fetchedAt: Date
}

struct HomeFeedSnapshot: Sendable {
  let episodes: [PodcastEpisode]
  let metadata: [CatalogFeed]
  let updates: [ShowFeedUpdate]
}

struct EpisodeSearchSnapshot: Sendable {
  let episodes: [PodcastEpisode]
  let metadata: [CatalogFeed]

  static let empty = Self(episodes: [], metadata: [])
}

actor PodcastService {
  private struct HomeFeed: Sendable {
    let releases: [PodcastEpisode]
    let metadata: CatalogFeed
    let update: ShowFeedUpdate?
  }

  private struct FeedRequest {
    let id: UUID
    let task: Task<Void, Never>
    var waiters: [UUID: CheckedContinuation<FeedCache.Entry, Error>]
  }

  private let http: PodcastHTTPClient
  private let cache: FeedCache
  private let decoder = FeedDecoder()
  private let referencedEpisodes: @MainActor @Sendable (PodcastShow.ID) async -> [PodcastEpisode]
  private static let feedLifetime: TimeInterval = 600
  private let storefront: String
  private var searchResults: [String: SearchResult] = [:]
  private var episodeSearchResults: [String: EpisodeSearchResult] = [:]
  private var feedsInFlight: [PodcastShow.ID: FeedRequest] = [:]

  init(
    cacheDirectory: URL, identityDirectory: URL? = nil, storefront: String? = nil,
    session: URLSession? = nil,
    referencedEpisodes: @escaping @MainActor @Sendable (PodcastShow.ID) async -> [PodcastEpisode] =
      {
        _ in []
      }
  ) {
    http = PodcastHTTPClient(session: session)
    cache = FeedCache(directory: cacheDirectory, identityDirectory: identityDirectory)
    self.referencedEpisodes = referencedEpisodes
    let code = (storefront ?? Locale.current.region?.identifier ?? "US").uppercased()
    self.storefront =
      code.utf8.count == 2 && code.utf8.allSatisfy { (65...90).contains($0) } ? code : "US"
  }

  func search(_ query: String) async throws -> [PodcastShow] {
    let term = Self.searchTerm(query)
    guard !term.isEmpty else { return [] }
    let key = term.lowercased()
    if let existing = searchResults[key], existing.expires > .now {
      return existing.shows.map(cache.updatedMetadata)
    }
    let response = try await searchDirectory([
      URLQueryItem(name: "term", value: term), URLQueryItem(name: "entity", value: "podcast"),
      URLQueryItem(name: "limit", value: "35"),
    ])
    var seen = Set<PodcastShow.ID>()
    let shows = response.results.compactMap { record -> PodcastShow? in
      guard let show = record.show, record.kind == "podcast" else { return nil }
      let known = cache.updatedMetadata(show)
      return seen.insert(known.id).inserted ? known : nil
    }
    if searchResults.count >= 32,
      let oldest = searchResults.min(by: { $0.value.expires < $1.value.expires })
    {
      searchResults.removeValue(forKey: oldest.key)
    }
    searchResults[key] = SearchResult(shows: shows)
    return shows
  }

  func feed(for show: PodcastShow, refresh: Bool = false) async throws -> CatalogFeed {
    try await loadFeed(show, refresh: refresh)
  }

  func feed(at url: URL, refresh: Bool = false) async throws -> CatalogFeed {
    guard let url = PodcastURL.https(url.absoluteString, upgradingHTTP: false) else {
      throw PodcastServiceError.invalidURL
    }
    let show = PodcastShow(
      id: PodcastURL.digest(url.absoluteString), title: "", author: "", summary: "", feedURL: url,
      artworkURL: nil)
    return try await loadFeed(show, refresh: refresh)
  }

  func cachedFeed(for show: PodcastShow) -> CatalogFeed? {
    cachedFeed(for: cache.updatedMetadata(show).id)
  }

  func cachedFeed(for id: PodcastShow.ID) -> CatalogFeed? {
    cache.entry(for: id).map { CatalogFeed(feed: $0.feed, fetchedAt: $0.fetchedAt) }
  }

  func cachedEpisode(matching episode: PodcastEpisode) -> PodcastEpisode? {
    cache.entry(for: episode.showID)?.feed.episodes.first { $0.id == episode.id }
  }

  func automationUpdate(for showID: PodcastShow.ID, preferences: ShowFeedPreferences)
    -> ShowFeedUpdate?
  {
    guard preferences.checksForUpdates, let entry = cache.entry(for: showID),
      entry.fetchedAt.timeIntervalSinceNow > -Self.feedLifetime
    else { return nil }
    return ShowFeedUpdate(
      feed: entry.feed, preferences: preferences, fetchedAt: entry.fetchedAt, now: .now)
  }

  func searchCachedShows(_ query: String, followed: [PodcastShow]) -> [PodcastShow] {
    let term = Self.searchTerm(query)
    guard !term.isEmpty else { return [] }
    var seen = Set<PodcastShow.ID>()
    var matches: [PodcastShow] = []
    for source in followed + cache.knownShows {
      let show = cache.updatedMetadata(source)
      guard
        show.title.localizedStandardContains(term) || show.author.localizedStandardContains(term),
        seen.insert(show.id).inserted
      else { continue }
      matches.append(show)
      if matches.count == 35 { break }
    }
    return matches
  }

  func loadHome(
    for shows: [PodcastShow], tracking episodeIDs: Set<PodcastEpisode.ID>, refresh: Bool,
    preferences: [PodcastShow.ID: ShowFeedPreferences] = [:],
    publish: @MainActor @Sendable (HomeFeedSnapshot) async -> Void
  ) async {
    let now = Date.now
    var feeds: [PodcastShow.ID: HomeFeed] = [:]
    var toRefresh: [PodcastShow] = []
    for input in shows {
      guard !Task.isCancelled else { return }
      let show = cache.updatedMetadata(input)
      let entry = cache.entry(for: show.id)
      let needsRefresh =
        refresh || entry.map { now.timeIntervalSince($0.fetchedAt) >= Self.feedLifetime } != false
      if let entry {
        feeds[input.id] = Self.project(
          CatalogFeed(
            feed: cache.updatedFeed(entry.feed, with: input), fetchedAt: entry.fetchedAt),
          tracking: episodeIDs, now: now, preferences: needsRefresh ? nil : preferences[input.id])
      }
      if needsRefresh { toRefresh.append(input) }
    }
    await publish(Self.homeSnapshot(feeds.values))
    guard !Task.isCancelled, !toRefresh.isEmpty else { return }

    await withTaskGroup(of: (PodcastShow.ID, HomeFeed?).self) { group in
      for (index, show) in toRefresh.enumerated() {
        if index >= 4, let completed = await group.next() {
          if let feed = completed.1 { feeds[completed.0] = feed }
        }
        guard !Task.isCancelled else { return }
        group.addTask {
          let feed = try? await self.loadFeed(show, refresh: true)
          return (
            show.id,
            feed.map {
              Self.project(
                $0, tracking: episodeIDs, now: .now, preferences: preferences[show.id])
            }
          )
        }
      }
      for await completed in group {
        if let feed = completed.1 { feeds[completed.0] = feed }
      }
    }
    if !Task.isCancelled { await publish(Self.homeSnapshot(feeds.values)) }
  }

  private static func homeSnapshot(_ feeds: some Sequence<HomeFeed>) -> HomeFeedSnapshot {
    HomeFeedSnapshot(
      episodes: sortedReleases(feeds.flatMap(\.releases)), metadata: feeds.map(\.metadata),
      updates: feeds.compactMap(\.update))
  }

  private static func project(
    _ snapshot: CatalogFeed, tracking episodeIDs: Set<PodcastEpisode.ID>, now: Date,
    preferences: ShowFeedPreferences?
  ) -> HomeFeed {
    let feed = snapshot.feed
    let cutoff = now.addingTimeInterval(-30 * 86_400)
    var releases: [PodcastEpisode] = []
    var tracked: [PodcastEpisode] = []
    for episode in feed.episodes {
      let isRecent = episode.publishedAt.map { $0 >= cutoff && $0 <= now } ?? false
      if isRecent { releases.append(episode) }
      if isRecent || episodeIDs.contains(episode.id) { tracked.append(episode) }
    }
    let update = preferences.flatMap { preferences in
      preferences.checksForUpdates
        ? ShowFeedUpdate(
          feed: feed, preferences: preferences, fetchedAt: snapshot.fetchedAt, now: now)
        : nil
    }
    return HomeFeed(
      releases: releases,
      metadata: CatalogFeed(
        feed: PodcastFeed(show: feed.show, episodes: tracked), fetchedAt: snapshot.fetchedAt),
      update: update)
  }

  private static func sortedReleases(_ episodes: [PodcastEpisode]) -> [PodcastEpisode] {
    var seen = Set<PodcastEpisode.ID>()
    return episodes.filter { seen.insert($0.id).inserted }.sorted { lhs, rhs in
      let left = lhs.publishedAt ?? .distantPast
      let right = rhs.publishedAt ?? .distantPast
      return left == right ? lhs.id < rhs.id : left > right
    }
  }

  func searchCachedEpisodes(_ query: String, tracking episodeIDs: Set<PodcastEpisode.ID>)
    -> EpisodeSearchSnapshot
  {
    let term = Self.searchTerm(query)
    guard !term.isEmpty else { return .empty }
    var episodes: [PodcastEpisode] = []
    var feeds: [CatalogFeed] = []
    for showID in cache.recentFeedIDs.prefix(12) {
      guard let snapshot = cachedFeed(for: showID) else { continue }
      let matches = snapshot.feed.episodes.lazy.filter {
        $0.title.localizedStandardContains(term) || $0.showTitle.localizedStandardContains(term)
      }
      let previousCount = episodes.count
      episodes.append(contentsOf: matches.prefix(24 - episodes.count))
      if episodes.count != previousCount { feeds.append(snapshot) }
      if episodes.count == 24 { break }
    }
    return Self.searchSnapshot(episodes, feeds: feeds, tracking: episodeIDs)
  }

  func searchEpisodes(_ query: String, tracking episodeIDs: Set<PodcastEpisode.ID>) async throws
    -> EpisodeSearchSnapshot
  {
    let term = Self.searchTerm(query)
    guard !term.isEmpty else { return .empty }
    let key = term.lowercased()
    if let existing = episodeSearchResults[key], existing.expires > .now {
      let feeds = existing.showIDs.compactMap { cachedFeed(for: $0) }
      return Self.searchSnapshot(existing.episodes, feeds: feeds, tracking: episodeIDs)
    }
    let response = try await searchDirectory([
      URLQueryItem(name: "term", value: term),
      URLQueryItem(name: "entity", value: "podcastEpisode"),
      URLQueryItem(name: "limit", value: "18"),
    ])

    var candidates: [(record: DirectoryRecord, show: PodcastShow)] = []
    var selectedShows = [PodcastShow.ID: PodcastShow]()
    for record in response.results where record.kind == "podcast-episode" {
      guard let show = record.show else { continue }
      let known = cache.updatedMetadata(show)
      guard selectedShows[known.id] != nil || selectedShows.count < 4 else { continue }
      selectedShows[known.id] = known
      candidates.append((record, known))
    }
    let feeds = await withTaskGroup(of: (PodcastShow.ID, CatalogFeed?).self) { group in
      for (id, show) in selectedShows {
        group.addTask { (id, try? await self.feed(for: show)) }
      }
      var result: [PodcastShow.ID: CatalogFeed] = [:]
      while let (id, feed) = await group.next() {
        result[id] = feed
      }
      return result
    }
    try Task.checkCancellation()
    var seen = Set<PodcastEpisode.ID>()
    let episodes = candidates.compactMap { record, show -> PodcastEpisode? in
      guard let snapshot = feeds[show.id], let episode = record.match(in: snapshot.feed) else {
        return nil
      }
      return seen.insert(episode.id).inserted ? episode : nil
    }
    if episodeSearchResults.count >= 16,
      let oldest = episodeSearchResults.min(by: { $0.value.expires < $1.value.expires })
    {
      episodeSearchResults.removeValue(forKey: oldest.key)
    }
    let showIDs = Set(feeds.values.map(\.feed.show.id))
    episodeSearchResults[key] = EpisodeSearchResult(episodes: episodes, showIDs: showIDs)
    return Self.searchSnapshot(
      episodes, feeds: showIDs.compactMap { cachedFeed(for: $0) }, tracking: episodeIDs)
  }

  private static func searchSnapshot(
    _ matches: [PodcastEpisode], feeds: [CatalogFeed], tracking episodeIDs: Set<PodcastEpisode.ID>
  ) -> EpisodeSearchSnapshot {
    let matched = Set(matches.map(\.id))
    let relevant = episodeIDs.union(matched)
    var current: [PodcastEpisode.ID: PodcastEpisode] = [:]
    let metadata = feeds.map { snapshot in
      let episodes = snapshot.feed.episodes.filter { relevant.contains($0.id) }
      for episode in episodes where matched.contains(episode.id) { current[episode.id] = episode }
      return CatalogFeed(
        feed: PodcastFeed(show: snapshot.feed.show, episodes: episodes),
        fetchedAt: snapshot.fetchedAt)
    }
    return EpisodeSearchSnapshot(episodes: matches.map { current[$0.id] ?? $0 }, metadata: metadata)
  }

  private func loadFeed(_ input: PodcastShow, refresh: Bool) async throws -> CatalogFeed {
    try Task.checkCancellation()
    let show = cache.updatedMetadata(input)
    let existing = cache.entry(for: show.id)
    if !refresh, let existing, existing.fetchedAt.timeIntervalSinceNow > -Self.feedLifetime {
      return CatalogFeed(
        feed: cache.updatedFeed(existing.feed, with: input), fetchedAt: existing.fetchedAt)
    }

    do {
      let entry = try await requestFeed(show, existing: existing)
      try Task.checkCancellation()
      return CatalogFeed(
        feed: cache.updatedFeed(entry.feed, with: input), fetchedAt: entry.fetchedAt)
    } catch {
      try Task.checkCancellation()
      if !refresh, let existing {
        return CatalogFeed(
          feed: cache.updatedFeed(existing.feed, with: input), fetchedAt: existing.fetchedAt)
      }
      throw error
    }
  }

  private func requestFeed(_ show: PodcastShow, existing: FeedCache.Entry?) async throws
    -> FeedCache.Entry
  {
    let waiter = UUID()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        guard !Task.isCancelled else {
          continuation.resume(throwing: CancellationError())
          return
        }
        if feedsInFlight[show.id] != nil {
          feedsInFlight[show.id]?.waiters[waiter] = continuation
          return
        }
        let id = UUID()
        let task = Task {
          let result: Result<FeedCache.Entry, Error>
          do { result = .success(try await fetchFeed(show, existing: existing)) } catch {
            result = .failure(error)
          }
          guard feedsInFlight[show.id]?.id == id,
            let completed = feedsInFlight.removeValue(forKey: show.id)
          else { return }
          for pending in completed.waiters.values { pending.resume(with: result) }
        }
        feedsInFlight[show.id] = FeedRequest(id: id, task: task, waiters: [waiter: continuation])
      }
    } onCancel: {
      Task { await self.cancelWaiter(waiter, for: show.id) }
    }
  }

  private func cancelWaiter(_ waiter: UUID, for showID: PodcastShow.ID) {
    guard let pending = feedsInFlight[showID]?.waiters.removeValue(forKey: waiter) else { return }
    pending.resume(throwing: CancellationError())
    if feedsInFlight[showID]?.waiters.isEmpty == true {
      feedsInFlight.removeValue(forKey: showID)?.task.cancel()
    }
  }

  private func fetchFeed(_ show: PodcastShow, existing: FeedCache.Entry?) async throws
    -> FeedCache.Entry
  {
    guard let url = PodcastURL.https(show.feedURL.absoluteString) else {
      throw PodcastServiceError.invalidURL
    }
    var request = URLRequest(url: url)
    request.setValue(
      "application/rss+xml, application/atom+xml, application/xml, text/xml, */*;q=0.3",
      forHTTPHeaderField: "Accept")
    request.setValue(existing?.etag, forHTTPHeaderField: "If-None-Match")
    request.setValue(existing?.lastModified, forHTTPHeaderField: "If-Modified-Since")
    let response = try await http.fetch(request, limit: 16 * 1_024 * 1_024)
    try Task.checkCancellation()
    if response.http.statusCode == 304, var existing {
      existing.fetchedAt = .now
      existing.etag = response.http.value(forHTTPHeaderField: "ETag") ?? existing.etag
      existing.lastModified =
        response.http.value(forHTTPHeaderField: "Last-Modified") ?? existing.lastModified
      cache.storeValidation(existing)
      return existing
    }
    let canonical = response.canonicalURL
    let id = existing?.feed.show.id ?? cache.identifier(for: show, resolvedURL: canonical)
    let previous = existing ?? cache.entry(for: id)
    let basis = PodcastShow(
      id: id, title: show.title, author: show.author, summary: show.summary, feedURL: canonical,
      artworkURL: show.artworkURL, websiteURL: show.websiteURL, directoryID: show.directoryID,
      isSerial: show.isSerial)
    let referenced = await referencedEpisodes(id)
    let feed = try await decoder.parse(
      response.data, baseURL: response.http.url ?? canonical, source: basis,
      previous: previous?.feed, referenced: referenced)
    try Task.checkCancellation()
    let entry = FeedCache.Entry(
      feed: feed, fetchedAt: .now, etag: response.http.value(forHTTPHeaderField: "ETag"),
      lastModified: response.http.value(forHTTPHeaderField: "Last-Modified"))
    cache.store(entry, alias: url)
    return entry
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

private actor FeedDecoder {
  func parse(
    _ data: Data, baseURL: URL, source: PodcastShow, previous: PodcastFeed?,
    referenced: [PodcastEpisode]
  ) throws -> PodcastFeed {
    try Task.checkCancellation()
    return try PodcastFeedParser.parse(
      data, baseURL: baseURL, source: source, previous: previous, referenced: referenced)
  }
}

enum PodcastServiceError: LocalizedError {
  case invalidURL
  case invalidFeed
  case feedTooLarge
  case offline
  case unavailable
  case httpStatus(Int)
  case unexpectedDirectoryResponse

  var errorDescription: String? {
    switch self {
    case .invalidURL: "Enter a public HTTPS podcast feed URL."
    case .invalidFeed: "This address didn’t return a valid podcast feed."
    case .feedTooLarge: "The publisher feed is too large to load."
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

private struct SearchResult {
  let shows: [PodcastShow]
  let expires = Date.now.addingTimeInterval(600)
}

private struct EpisodeSearchResult {
  let episodes: [PodcastEpisode]
  let showIDs: Set<PodcastShow.ID>
  let expires = Date.now.addingTimeInterval(300)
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

  func match(in feed: PodcastFeed) -> PodcastEpisode? {
    if let url = PodcastURL.https(episodeUrl),
      let episode = feed.episodes.first(where: { $0.audioURL == url })
    {
      return episode
    }
    if let guid = episodeGuid, !guid.isEmpty {
      let identity = PodcastURL.digest("guid:\(guid)")
      let matches = feed.episodes.filter { $0.publisherIdentity == identity }
      if matches.count == 1 { return matches[0] }
    }
    return nil
  }
}
