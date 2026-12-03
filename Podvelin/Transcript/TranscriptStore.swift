import Foundation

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

  static let shared = TranscriptStore()

  private static let responseLimit = 8 * 1_024 * 1_024

  private let directory: URL
  private let http: PodcastHTTPClient
  private var generating: URL?

  /// Transcripts made on this iPhone are kept in `directory`, and publishers' in a cache
  /// that keeps them as their HTTP headers allow.
  init(
    directory: URL = .applicationSupportDirectory.appending(path: "Podvelin/Transcripts/v1"),
    cache: URL = .cachesDirectory.appending(path: "Podvelin/Transcripts"),
    configuration: URLSessionConfiguration = .ephemeral
  ) {
    self.directory = directory
    http = PodcastHTTPClient(
      configuration: configuration,
      cache: URLCache(
        memoryCapacity: 2 * 1_024 * 1_024, diskCapacity: 64 * 1_024 * 1_024, directory: cache))
  }

  /// The transcript to read for the media that plays. Automatically, that's one made on this
  /// iPhone for that media, then the publisher's in order of preference, then one made on
  /// this iPhone for other media. Refreshing asks the publisher again first.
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

    let device = selection == .automatic ? deviceCopy(for: episode)?.1.copy(for: edition) : nil
    if !refresh, let device, device.canSeek { return device }

    // A publisher's transcript follows the media its feed lists now.
    let published = TranscriptMediaEdition(publisher)
    var failure: (any Error)?
    for source in sources {
      try Task.checkCancellation()
      do {
        let document = try await fetch(source, refresh: refresh)
        return Copy(document: document, canSeek: published.matches(edition))
      } catch {
        try Task.checkCancellation()
        failure = failure ?? error
      }
    }

    if let device { return device }
    if !publisher.transcriptSources.isEmpty, sources.isEmpty { throw TranscriptError.unsupported }
    throw failure ?? TranscriptError.unavailable
  }

  func hasDeviceCopy(for episode: PodcastEpisode) -> Bool {
    !deviceFiles(for: episode.id).isEmpty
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
    // The copy for the media that plays now replaces ones made for the episode's earlier media.
    for url in deviceFiles(for: episode.id) where url.lastPathComponent != cache.lastPathComponent {
      try? FileManager.default.removeItem(at: url)
    }
    return Copy(document: document, canSeek: true)
  }

  func removeDeviceCopy(for episode: PodcastEpisode) throws {
    let copies = deviceDirectory(for: episode.id)
    guard generating?.deletingLastPathComponent() != copies else {
      throw DeviceTranscriptError.busy
    }
    for url in deviceFiles(for: episode.id) { try FileManager.default.removeItem(at: url) }
  }

  /// Whether an episode has a transcript to offer: one its publisher lists, one this iPhone
  /// can make from the downloaded file, or one it made before.
  nonisolated static func offersTranscript(
    publisherSources: [EpisodeTranscriptSource], localAudio: URL?, hasDeviceCopy: Bool
  ) -> Bool {
    !preferredSources(from: publisherSources).isEmpty
      || DeviceTranscriptGenerator.canTranscribe(localAudio) || hasDeviceCopy
  }

  nonisolated static func preferredSources(
    from sources: [EpisodeTranscriptSource]
  ) -> [EpisodeTranscriptSource] {
    let languages = Locale.preferredLanguages
      .compactMap { Locale(identifier: $0).language.languageCode?.identifier }
    var seen: Set<URL> = []
    return sources.filter { PodcastURL.isPublicHTTPS($0.url) && seen.insert($0.url).inserted }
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

  private func fetch(_ source: EpisodeTranscriptSource, refresh: Bool) async throws
    -> TranscriptDocument
  {
    var request = URLRequest(url: source.url)
    if refresh { request.cachePolicy = .reloadRevalidatingCacheData }
    request.setValue(
      "text/vtt, application/x-subrip, application/json, text/html, text/plain, */*;q=0.5",
      forHTTPHeaderField: "Accept"
    )
    let response: PodcastHTTPClient.Response
    do {
      response = try await http.fetch(request, limit: Self.responseLimit)
    } catch PodcastServiceError.invalidURL {
      throw TranscriptError.unsupported
    } catch PodcastServiceError.responseTooLarge {
      throw TranscriptError.limitExceeded
    } catch is PodcastServiceError {
      throw TranscriptError.downloadFailed
    }
    return try TranscriptParser.parse(
      response.data, source: source, responseType: response.http.mimeType)
  }

  private func deviceCopy(for episode: PodcastEpisode) -> (URL, StoredTranscript)? {
    let edition = TranscriptMediaEdition(episode)
    let url = deviceURL(for: episode.id, edition: edition)
    if let copy = read(StoredTranscript.self, at: url) { return (url, copy) }
    var recent: (URL, StoredTranscript)?
    for url in deviceFiles(for: episode.id) {
      guard let copy = read(StoredTranscript.self, at: url) else { continue }
      if copy.edition.matches(edition) { return (url, copy) }
      if recent == nil { recent = (url, copy) }
    }
    return recent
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

  private func read<Value: Decodable>(_ type: Value.Type, at url: URL) -> Value? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(type, from: data)
  }

  private func save(_ value: some Encodable, at url: URL) throws {
    try directory.createDirectoryExcludedFromBackup()
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(value).write(to: url, options: .atomic)
  }
}
