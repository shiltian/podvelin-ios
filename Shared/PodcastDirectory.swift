import Foundation

/// Searches Apple's public podcast directory.
struct PodcastDirectory: Sendable {
  private let http: PodcastHTTPClient
  private let storefront: String

  init(http: PodcastHTTPClient, storefront: String? = nil) {
    self.http = http
    let code = (storefront ?? Locale.current.region?.identifier ?? "US").uppercased()
    self.storefront =
      code.utf8.count == 2 && code.utf8.allSatisfy { (65...90).contains($0) } ? code : "US"
  }

  func shows(matching term: String) async throws -> [PodcastShow] {
    try await search([
      URLQueryItem(name: "term", value: term), URLQueryItem(name: "entity", value: "podcast"),
      URLQueryItem(name: "limit", value: "35"),
    ]).results.compactMap { $0.kind == "podcast" ? $0.show : nil }
  }

  func episodes(matching term: String) async throws -> [DirectoryRecord] {
    try await search([
      URLQueryItem(name: "term", value: term),
      URLQueryItem(name: "entity", value: "podcastEpisode"),
      URLQueryItem(name: "limit", value: "18"),
    ]).results.filter { $0.kind == "podcast-episode" }
  }

  private func search(_ parameters: [URLQueryItem]) async throws -> DirectoryResponse {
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

  static func searchTerm(_ query: String) -> String {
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
    case .httpStatus(let status): status == 429 || (500...599).contains(status)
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

private struct DirectoryResponse: Decodable {
  let results: [DirectoryRecord]
}

struct DirectoryRecord: Decodable {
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
