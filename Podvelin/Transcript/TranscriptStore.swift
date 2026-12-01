import Foundation
import OSLog

enum TranscriptSourceSelection: Hashable, Sendable {
  case automatic
  case publisher(EpisodeTranscriptSource)
  case onDevice
}

struct TranscriptMediaEdition: Codable, Sendable {
  let audioURL: URL
  let duration: TimeInterval?

  init(audioURL: URL, duration: TimeInterval?) {
    self.audioURL = audioURL
    self.duration = duration
  }

  init(_ episode: PodcastEpisode) {
    self.init(audioURL: episode.audioURL, duration: episode.duration)
  }

  var key: String {
    guard var components = URLComponents(url: audioURL, resolvingAgainstBaseURL: false) else {
      return audioURL.absoluteString
    }
    let signingParameters: Set<String> = [
      "token", "sig", "signature", "expires", "policy", "key-pair-id", "hdnts",
    ]
    // Keep query parameters such as an edition or format selector in the media identity.
    let selectors = components.queryItems?.filter {
      let name = $0.name.lowercased()
      return !signingParameters.contains(name) && !name.hasPrefix("x-amz-")
        && !name.hasPrefix("x-goog-")
    }
    components.queryItems = selectors?.isEmpty == false ? selectors : nil
    components.fragment = nil
    return components.url?.absoluteString ?? audioURL.absoluteString
  }

  var identifier: String {
    [key, duration.map { String($0) } ?? ""].joined(separator: "\n")
  }

  func matches(_ other: Self) -> Bool {
    guard key == other.key else { return false }
    guard let duration, let otherDuration = other.duration else { return true }
    return abs(duration - otherDuration) <= max(2, max(duration, otherDuration) * 0.01)
  }
}

actor TranscriptStore {
  enum DeviceCopyAvailability: Equatable, Sendable {
    case missing, olderEdition, matchingEdition
  }

  struct Copy: Sendable {
    let document: TranscriptDocument
    let canSeek: Bool
  }

  private struct StoredTranscript: Codable {
    let edition: TranscriptMediaEdition
    let document: TranscriptDocument

    func copy(for media: TranscriptMediaEdition) -> Copy {
      Copy(document: document, canSeek: edition.matches(media))
    }
  }

  private struct PublisherCopy: Codable {
    let media: StoredTranscript
    let storedAt: Date
    let headers: [String: String]

    var policy: HTTPResourcePolicy {
      HTTPResourcePolicy(headers: headers, storedAt: storedAt, defaultFreshness: 7 * 86_400)
    }
  }

  private enum PublisherReply {
    case content(TranscriptDocument, headers: [String: String])
    case notModified(HTTPURLResponse)
    case temporarilyUnavailable
  }

  static let shared = TranscriptStore()

  private static let responseLimit = 8 * 1_024 * 1_024
  private static let publisherDiskLimit = 64 * 1_024 * 1_024
  private static let log = Logger(category: "Transcript")

  private let directory: URL
  private let session: URLSession
  private var generating: URL?

  init(
    directory: URL = .applicationSupportDirectory.appending(path: "Podvelin/Transcripts/v1"),
    session: URLSession? = nil
  ) {
    self.directory = directory
    self.session = session ?? Self.publisherSession()
  }

  func load(
    for episode: PodcastEpisode,
    publisherEpisode: PodcastEpisode? = nil,
    selection: TranscriptSourceSelection = .automatic,
    refresh: Bool = false
  ) async throws -> Copy {
    let edition = TranscriptMediaEdition(episode)
    let publisher = publisherEpisode ?? episode
    let sources: [EpisodeTranscriptSource]
    switch selection {
    case .automatic:
      sources = Self.preferredSources(from: publisher.transcriptSources)
    case .publisher(let source):
      sources = [source]
    case .onDevice:
      guard let (_, saved) = deviceCopy(for: episode) else {
        throw DeviceTranscriptError.missing
      }
      return saved.copy(for: edition)
    }

    let cached = sources.map { publisherCopy(for: publisher, source: $0, legacyEpisode: episode) }
    if !refresh {
      for saved in cached.compactMap({ $0 }) where saved.policy.expires > .now {
        return saved.media.copy(for: edition)
      }
    }

    let device = selection == .automatic ? deviceCopy(for: episode)?.1.copy(for: edition) : nil
    if !refresh, let device, device.canSeek { return device }

    var failure: (any Error)?
    for (source, previous) in zip(sources, cached) {
      try Task.checkCancellation()
      do {
        let reply = try await fetch(source, previous: previous)
        let saved: PublisherCopy
        switch reply {
        case .content(let document, let headers):
          let media = StoredTranscript(
            edition: TranscriptMediaEdition(publisher), document: document)
          saved = PublisherCopy(media: media, storedAt: .now, headers: headers)
        case .notModified(let response):
          guard let previous else { throw TranscriptError.downloadFailed }
          saved = PublisherCopy(
            media: previous.media, storedAt: .now,
            headers: HTTPResourcePolicy.revalidatedHeaders(previous.headers, by: response))
        case .temporarilyUnavailable:
          if let previous, previous.policy.allowsStale { return previous.media.copy(for: edition) }
          throw TranscriptError.downloadFailed
        }
        storePublisherCopy(saved, at: publisherURL(for: episode.id, source: source))
        return saved.media.copy(for: edition)
      } catch {
        try Task.checkCancellation()
        if let previous, previous.policy.allowsStale, HTTPResourcePolicy.canReuseAfter(error) {
          return previous.media.copy(for: edition)
        }
        failure = failure ?? error
      }
    }

    if let device { return device }
    if !publisher.transcriptSources.isEmpty, sources.isEmpty { throw TranscriptError.unsupported }
    throw failure ?? TranscriptError.unavailable
  }

  func hasDeviceCopy(for episode: PodcastEpisode) -> Bool {
    FileManager.default.fileExists(atPath: legacyURL(for: episode, sourceID: "device").path)
      || !deviceFiles(for: episode.id).isEmpty
  }

  func deviceCopyAvailability(for episode: PodcastEpisode) -> DeviceCopyAvailability {
    guard let (_, copy) = deviceCopy(for: episode) else { return .missing }
    return copy.edition.matches(TranscriptMediaEdition(episode)) ? .matchingEdition : .olderEdition
  }

  func generate(
    for episode: PodcastEpisode, localAudio: URL, locale: Locale
  ) async throws -> Copy {
    let edition = TranscriptMediaEdition(episode)
    let cache = deviceURL(for: episode.id, edition: edition)
    guard generating == nil else { throw DeviceTranscriptError.busy }
    generating = cache
    defer { generating = nil }

    let document = try await DeviceTranscriptGenerator.generate(from: localAudio, locale: locale)
    try Task.checkCancellation()
    do {
      try save(StoredTranscript(edition: edition, document: document), at: cache)
    } catch {
      throw DeviceTranscriptError.saveFailed
    }
    return Copy(document: document, canSeek: true)
  }

  func removeDeviceCopy(for episode: PodcastEpisode) throws {
    let copies = deviceDirectory(for: episode.id)
    guard generating?.deletingLastPathComponent() != copies else {
      throw DeviceTranscriptError.busy
    }
    guard let (url, _) = deviceCopy(for: episode) else { return }
    try FileManager.default.removeItem(at: url)
  }

  nonisolated static func preferredSources(
    from sources: [EpisodeTranscriptSource]
  ) -> [EpisodeTranscriptSource] {
    let languages = Locale.preferredLanguages
      .compactMap { Locale(identifier: $0).language.languageCode?.identifier }
    var seen: Set<URL> = []
    return sources.filter { Self.isPublicHTTPS($0.url) && seen.insert($0.url).inserted }
      .enumerated()
      .map { index, source in
        let language = source.language.flatMap {
          Locale(identifier: $0).language.languageCode?.identifier
        }
        let languagePriority =
          language.flatMap { languages.firstIndex(of: $0) }
          ?? (language == nil ? languages.count : languages.count + 1)
        let formatPriority =
          TranscriptFormat.declared(by: source)?.priority
          ?? TranscriptFormat.allCases.count
        return (source, languagePriority, formatPriority, index)
      }.sorted { ($0.1, $0.2, $0.3) < ($1.1, $1.2, $1.3) }
      .map(\.0)
  }

  private func fetch(_ source: EpisodeTranscriptSource, previous: PublisherCopy?) async throws
    -> PublisherReply
  {
    guard Self.isPublicHTTPS(source.url) else { throw TranscriptError.unsupported }
    var request = URLRequest(url: source.url, cachePolicy: .reloadIgnoringLocalCacheData)
    request.setValue(
      "text/vtt, application/x-subrip, application/json, text/html, text/plain, */*;q=0.5",
      forHTTPHeaderField: "Accept"
    )
    request.setValue(previous?.headers["etag"], forHTTPHeaderField: "If-None-Match")
    request.setValue(previous?.headers["last-modified"], forHTTPHeaderField: "If-Modified-Since")
    let (bytes, response) = try await session.bytes(for: request)
    guard let response = response as? HTTPURLResponse, let url = response.url,
      Self.isPublicHTTPS(url)
    else { throw TranscriptError.downloadFailed }
    if response.statusCode == 304 { return .notModified(response) }
    if [500, 502, 503, 504].contains(response.statusCode) { return .temporarilyUnavailable }
    guard (200..<300).contains(response.statusCode), response.statusCode != 206 else {
      throw TranscriptError.downloadFailed
    }
    guard response.expectedContentLength <= Self.responseLimit else {
      throw TranscriptError.limitExceeded
    }
    var payload = Data()
    if response.expectedContentLength > 0 {
      payload.reserveCapacity(Int(response.expectedContentLength))
    }
    for try await byte in bytes {
      guard payload.count < Self.responseLimit else { throw TranscriptError.limitExceeded }
      payload.append(byte)
    }
    try Task.checkCancellation()
    let document = try TranscriptParser.parse(
      payload, source: source, responseType: response.mimeType)
    return .content(document, headers: HTTPResourcePolicy.headers(from: response))
  }

  private func deviceCopy(for episode: PodcastEpisode) -> (URL, StoredTranscript)? {
    let edition = TranscriptMediaEdition(episode)
    let url = deviceURL(for: episode.id, edition: edition)
    if let copy = read(StoredTranscript.self, at: url) { return (url, copy) }

    let legacy = legacyURL(for: episode, sourceID: "device")
    if let document = read(TranscriptDocument.self, at: legacy) {
      let copy = StoredTranscript(edition: edition, document: document)
      if (try? save(copy, at: url)) != nil {
        try? FileManager.default.removeItem(at: legacy)
        return (url, copy)
      }
      return (legacy, copy)
    }
    var recent: (URL, StoredTranscript)?
    for url in deviceFiles(for: episode.id) {
      guard let copy = read(StoredTranscript.self, at: url) else { continue }
      if copy.edition.matches(edition) { return (url, copy) }
      if recent == nil { recent = (url, copy) }
    }
    return recent
  }

  private func publisherCopy(
    for episode: PodcastEpisode, source: EpisodeTranscriptSource, legacyEpisode: PodcastEpisode
  ) -> PublisherCopy? {
    let url = publisherURL(for: episode.id, source: source)
    if let copy = read(PublisherCopy.self, at: url) { return copy }
    for candidate in [episode, legacyEpisode] {
      let legacy = legacyURL(for: candidate, sourceID: source.url.absoluteString)
      guard let document = read(TranscriptDocument.self, at: legacy) else { continue }
      let storedAt =
        (try? legacy.resourceValues(forKeys: [.contentModificationDateKey]))?
        .contentModificationDate ?? .distantPast
      let media = StoredTranscript(edition: TranscriptMediaEdition(candidate), document: document)
      let copy = PublisherCopy(media: media, storedAt: storedAt, headers: [:])
      if storePublisherCopy(copy, at: url) { try? FileManager.default.removeItem(at: legacy) }
      return copy
    }
    return nil
  }

  @discardableResult
  private func storePublisherCopy(_ copy: PublisherCopy, at url: URL) -> Bool {
    guard copy.policy.allowsStorage else {
      try? FileManager.default.removeItem(at: url)
      return false
    }
    do {
      try save(copy, at: url)
      prunePublisherCopies()
      return true
    } catch {
      Self.log.error("Could not save the publisher transcript for offline reading.")
      return false
    }
  }

  private func prunePublisherCopies() {
    let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
    let files = files(in: publisherDirectory, keys: keys).compactMap { url -> (URL, Int, Date)? in
      guard let values = try? url.resourceValues(forKeys: keys), let size = values.fileSize else {
        return nil
      }
      return (url, size, values.contentModificationDate ?? .distantPast)
    }.sorted { $0.2 < $1.2 }
    var bytes = files.reduce(0) { $0 + $1.1 }
    for (url, size, _) in files where bytes > Self.publisherDiskLimit {
      if (try? FileManager.default.removeItem(at: url)) != nil { bytes -= size }
    }
  }

  private var publisherDirectory: URL {
    directory.appending(path: "Publisher", directoryHint: .isDirectory)
  }

  private func publisherURL(for id: PodcastEpisode.ID, source: EpisodeTranscriptSource) -> URL {
    let identity = [id, source.url.absoluteString, source.mediaType, source.language ?? ""]
    return publisherDirectory.appending(
      path: PodcastURL.digest(identity.joined(separator: "\n")) + ".json")
  }

  private func deviceDirectory(for id: PodcastEpisode.ID) -> URL {
    directory.appending(path: "Device/" + PodcastURL.digest(id), directoryHint: .isDirectory)
  }

  private func deviceURL(for id: PodcastEpisode.ID, edition: TranscriptMediaEdition) -> URL {
    deviceDirectory(for: id).appending(path: PodcastURL.digest(edition.identifier) + ".json")
  }

  private func deviceFiles(for id: PodcastEpisode.ID) -> [URL] {
    let keys: Set<URLResourceKey> = [.contentModificationDateKey]
    return files(in: deviceDirectory(for: id), keys: keys).sorted {
      let left = (try? $0.resourceValues(forKeys: keys))?.contentModificationDate ?? .distantPast
      let right = (try? $1.resourceValues(forKeys: keys))?.contentModificationDate ?? .distantPast
      return left > right
    }
  }

  private func files(in directory: URL, keys: Set<URLResourceKey>) -> [URL] {
    (try? FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
  }

  private func legacyURL(for episode: PodcastEpisode, sourceID: String) -> URL {
    let identity = [episode.id, episode.audioURL.absoluteString, sourceID].joined(separator: "\n")
    return directory.appending(path: PodcastURL.digest(identity) + ".json")
  }

  private func read<Value: Decodable>(_ type: Value.Type, at url: URL) -> Value? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(type, from: data)
  }

  private func save(_ value: some Encodable, at url: URL) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    var cacheDirectory = directory
    var settings = URLResourceValues()
    settings.isExcludedFromBackup = true
    try cacheDirectory.setResourceValues(settings)
    try JSONEncoder().encode(value).write(to: url, options: .atomic)
  }

  private static func publisherSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpShouldSetCookies = false
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.timeoutIntervalForRequest = 15
    configuration.timeoutIntervalForResource = 25
    return URLSession(configuration: configuration, delegate: HTTPSRedirects(), delegateQueue: nil)
  }

  fileprivate nonisolated static func isPublicHTTPS(_ url: URL) -> Bool {
    url.scheme?.lowercased() == "https" && url.host != nil && url.user == nil && url.password == nil
  }
}

private final class HTTPSRedirects: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
  ) async -> URLRequest? {
    guard let url = request.url, TranscriptStore.isPublicHTTPS(url) else { return nil }
    return request
  }
}
