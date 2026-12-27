import Foundation

enum TranscriptSourceSelection: Hashable, Sendable {
  case automatic
  case publisher(EpisodeTranscriptSource)
  case onDevice
}

struct TranscriptMediaEdition: Codable, Equatable, Sendable {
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
    case missing, olderEdition, partial, complete
  }

  struct Copy: Sendable {
    let document: TranscriptDocument
    let canSeek: Bool
    var isComplete = true
  }

  private struct StoredTranscript: Codable {
    let edition: TranscriptMediaEdition
    let document: TranscriptDocument
    /// How long its media is, and the parts of it that are made. Nil for ones made whole by
    /// earlier versions of the app.
    var duration: TimeInterval?
    var made: [Range<TimeInterval>]?

    /// What it's a transcript of, which is whole when nothing says otherwise.
    var transcript: DeviceTranscript {
      DeviceTranscript(
        edition: edition, language: document.language ?? "", duration: duration ?? 0,
        made: RangeSet(made ?? []),
        passages: document.cues.map {
          TranscriptDocument.Passage(text: $0.text, start: $0.start, end: $0.end)
        })
    }

    /// Whether its times are those of an edition's media, which may come with other ads each
    /// time it's loaded.
    func isTimed(to media: TranscriptMediaEdition, lasting length: TimeInterval?) -> Bool {
      guard edition.matches(media) else { return false }
      guard let duration, let length else { return true }
      return abs(duration - length) <= 2
    }

    func copy(for media: TranscriptMediaEdition, lasting length: TimeInterval?) -> Copy {
      Copy(
        document: document, canSeek: isTimed(to: media, lasting: length),
        isComplete: transcript.isComplete)
    }
  }

  static let shared = TranscriptStore()

  private static let responseLimit = 8 * 1_024 * 1_024

  private let directory: URL
  private let http: PodcastHTTPClient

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

  /// The transcript to read for the media that plays, whose length is known once it's loaded.
  /// Automatically, that's a whole one made on this iPhone for that media, then the publisher's
  /// in order of preference, then any other made on this iPhone. Refreshing asks the publisher
  /// again first.
  func load(
    for episode: PodcastEpisode,
    publisherEpisode: PodcastEpisode? = nil,
    lasting length: TimeInterval? = nil,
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
      guard let saved = deviceCopy(of: episode.id, in: edition) else {
        throw DeviceTranscriptError.missing
      }
      return saved.copy(for: edition, lasting: length)
    }

    let device =
      selection == .automatic
      ? deviceCopy(of: episode.id, in: edition)?.copy(for: edition, lasting: length) : nil
    if !refresh, let device, device.canSeek, device.isComplete { return device }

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

  func deviceCopyAvailability(
    for episode: PodcastEpisode, lasting length: TimeInterval?
  ) -> DeviceCopyAvailability {
    let edition = TranscriptMediaEdition(episode)
    guard let saved = deviceCopy(of: episode.id, in: edition) else { return .missing }
    guard saved.isTimed(to: edition, lasting: length) else { return .olderEdition }
    return saved.transcript.isComplete ? .complete : .partial
  }

  /// What's made of a transcript of media, when any of it is.
  func deviceTranscript(
    of id: PodcastEpisode.ID, in edition: TranscriptMediaEdition, lasting length: TimeInterval
  ) -> DeviceTranscript? {
    guard let saved = deviceCopy(of: id, in: edition), saved.isTimed(to: edition, lasting: length)
    else { return nil }
    return saved.transcript
  }

  /// Saves what's made of a transcript, once anything said is found.
  func save(_ transcript: DeviceTranscript, of id: PodcastEpisode.ID) throws {
    guard let document = transcript.document else { return }
    let url = deviceURL(for: id, edition: transcript.edition)
    do {
      try save(
        StoredTranscript(
          edition: transcript.edition, document: document, duration: transcript.duration,
          made: Array(transcript.made.ranges)),
        at: url)
    } catch {
      throw DeviceTranscriptError.saveFailed
    }
    // Once whole, it replaces ones made for the episode's earlier media.
    guard transcript.isComplete else { return }
    for earlier in deviceFiles(for: id) where earlier.lastPathComponent != url.lastPathComponent {
      try? FileManager.default.removeItem(at: earlier)
    }
  }

  func removeDeviceCopy(for id: PodcastEpisode.ID) throws {
    for url in deviceFiles(for: id) { try FileManager.default.removeItem(at: url) }
  }

  /// Whether an episode has a transcript to offer: one its publisher lists, one this iPhone
  /// can make from the audio at hand, or one it made before.
  nonisolated static func offersTranscript(
    publisherSources: [EpisodeTranscriptSource], audio: URL?, hasDeviceCopy: Bool
  ) -> Bool {
    !preferredSources(from: publisherSources).isEmpty
      || DeviceTranscriptGenerator.canTranscribe(audio) || hasDeviceCopy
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

  private func deviceCopy(
    of id: PodcastEpisode.ID, in edition: TranscriptMediaEdition
  ) -> StoredTranscript? {
    if let copy = read(StoredTranscript.self, at: deviceURL(for: id, edition: edition)) {
      return copy
    }
    var recent: StoredTranscript?
    for url in deviceFiles(for: id) {
      guard let copy = read(StoredTranscript.self, at: url) else { continue }
      if copy.edition.matches(edition) { return copy }
      if recent == nil { recent = copy }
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
