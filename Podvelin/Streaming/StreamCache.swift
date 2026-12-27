import AVFoundation
import Foundation
import OSLog
import UniformTypeIdentifiers

/// Keeps what episodes stream, so each part of an episode loads once: coming back to it after
/// the system ended the app plays what's kept at once, and loads only the rest.
///
/// The player keeps nothing of a stream itself. It's given an address only this cache can
/// answer, and the cache answers each part it asks for from the file, or else from the
/// publisher, keeping it on the way.
actor StreamCache {
  /// A stream opened for the player, until it's closed.
  struct Stream: Sendable {
    enum Media: Sendable {
      /// Some or all of it was kept before, and may no longer be what the publisher serves.
      case kept
      /// All of it loads, and is kept.
      case new
      /// The player loads it from the publisher, and none of it is kept.
      case unkept
    }

    let id: UUID
    let asset: AVURLAsset
    let media: Media
    fileprivate let name: String
  }

  /// Why a stream that started to load doesn't load now, though it's tried again.
  enum Trouble: Sendable {
    /// The publisher can't be reached.
    case connection
    /// The publisher answers with errors.
    case publisher
  }

  /// What to do about a stream that couldn't be played.
  enum Recovery: Sendable {
    /// Open it again: it may play without what was kept of it, or without keeping it.
    case reopen
    /// Wait for the publisher, which can't be reached.
    case wait
    case fail
  }

  private struct OpenStream {
    let name: String
    let source: URL
    let listedType: String?
    let requests: StreamRequests
    let onFailure: @Sendable (UUID) -> Void
    let onTrouble: @Sendable (UUID, Trouble?) -> Void
    var file: StreamFile?
    var trouble: Trouble?
    /// How much more may load of a stream that plays later, or nil when all of it may.
    var allowance: Int?
    var loads: [ObjectIdentifier: Task<Void, Never>] = [:]
    var failure: (any Error)?
  }

  private enum Failure: Error {
    /// The server doesn't give parts of the media.
    case unsupported
    /// The media at the stream's address is no longer what's kept.
    case changed
  }

  static let scheme = "podvelin-stream"
  /// The longest wait, in seconds, before a publisher that can't be reached is asked again, and
  /// one that answers with errors, which may be busy.
  static let longestRetryDelay = 4
  private static let longestErrorDelay = 30
  private static let pieceSize = 512 * 1_024
  private static let smallestCopy = 1_000_000
  /// The most that loads of a stream before it plays, in case it never does. A minute of audio
  /// is seldom over a quarter of this, besides any artwork in it.
  private static let aheadLimit = 4_000_000
  private static let log = Logger(category: "Streams")

  private nonisolated let queue = DispatchSerialQueue(
    label: AppIdentifier.scoped("streams"), qos: .userInitiated)
  nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

  private let directory: URL
  private let limit: Int
  private let session: URLSession
  private var streams: [UUID: OpenStream] = [:]
  /// Streams that failed while they were kept, which aren't kept again until the next launch.
  private var unkeepable: Set<String> = []

  init(
    directory: URL = .cachesDirectory.appending(
      path: "Podvelin/Streams", directoryHint: .isDirectory),
    limit: Int = 1_000_000_000, configuration: URLSessionConfiguration = .ephemeral
  ) {
    self.directory = directory
    self.limit = limit
    configuration.httpShouldSetCookies = false
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.timeoutIntervalForRequest = 15
    session = URLSession(configuration: configuration)
  }

  isolated deinit {
    for stream in streams.values { stop(stream) }
    session.invalidateAndCancel()
  }

  // MARK: Streams

  /// Opens an episode's stream for the player. `onFailure` is called when part of it can't be
  /// loaded: the player doesn't ask for that part again, or fail, but waits for it endlessly.
  /// `onTrouble` is called when loading it runs into trouble, and with nil once it loads again.
  func open(
    _ source: URL, listedType: String?, onFailure: @escaping @Sendable (UUID) -> Void = { _ in },
    onTrouble: @escaping @Sendable (UUID, Trouble?) -> Void = { _, _ in }
  ) -> Stream {
    let id = UUID()
    let name = Self.name(for: source)
    close(named: name)
    if unkeepable.contains(name) {
      return Stream(id: id, asset: AVURLAsset(url: source), media: .unkept, name: name)
    }
    let directory = directory.appending(path: name, directoryHint: .isDirectory)
    let file = StreamFile(in: directory)
    if file != nil { markUsed(directory) }
    trim(keeping: name)
    if let file, file.isComplete {
      return Stream(id: id, asset: AVURLAsset(url: file.mediaURL), media: .kept, name: name)
    }
    let requests = StreamRequests(cache: self, stream: id)
    let asset = AVURLAsset(url: Self.playerURL(for: source))
    asset.resourceLoader.setDelegate(requests, queue: queue)
    streams[id] = OpenStream(
      name: name, source: source, listedType: listedType, requests: requests,
      onFailure: onFailure, onTrouble: onTrouble, file: file)
    return Stream(id: id, asset: asset, media: file == nil ? .new : .kept, name: name)
  }

  /// Opens a stream that plays later, of which only the start loads, and nothing in Low Data
  /// Mode. It isn't opened if it's open or wouldn't load: it's all kept, or it can't be.
  func openAhead(
    _ source: URL, listedType: String?, onFailure: @escaping @Sendable (UUID) -> Void
  ) -> Stream? {
    let name = Self.name(for: source)
    guard !unkeepable.contains(name), !streams.values.contains(where: { $0.name == name }) else {
      return nil
    }
    let stream = open(source, listedType: listedType, onFailure: onFailure)
    guard streams[stream.id] != nil else { return nil }
    streams[stream.id]?.allowance = Self.aheadLimit
    return stream
  }

  /// Stops loading a stream the player is done with. What's kept stays.
  func close(_ stream: Stream) {
    if let stream = streams.removeValue(forKey: stream.id) { stop(stream) }
  }

  /// Closes a stream that couldn't be played, and returns what may play it. What was kept of it
  /// is removed, or if none was, it isn't kept from now on.
  func closeFailed(_ stream: Stream) -> Recovery {
    let failure = streams[stream.id]?.failure
    close(stream)
    switch stream.media {
    case .kept: break
    case .new:
      // Nothing is wrong with a stream that can't be reached.
      if failure is URLError { return .wait }
      unkeepable.insert(stream.name)
    case .unkept: return .fail
    }
    try? FileManager.default.removeItem(at: directory.appending(path: stream.name))
    return .reopen
  }

  /// Removes what's kept of episodes' streams, as once they're played.
  func remove(_ sources: [URL]) {
    let kept = Set(contents().map(\.lastPathComponent))
    for name in Set(sources.map(Self.name(for:))).intersection(kept) {
      close(named: name)
      try? FileManager.default.removeItem(at: directory.appending(path: name))
    }
  }

  /// Whether any of a stream may be kept.
  nonisolated func mayKeep(_ source: URL) -> Bool {
    let kept = directory.appending(path: Self.name(for: source), directoryHint: .isDirectory)
    return FileManager.default.fileExists(atPath: kept.path)
  }

  /// Copies what's kept of a stream, to download only the rest, unless hardly any is. The copy
  /// shares the original's storage, so even a large one takes no time.
  func copy(_ source: URL, to destination: URL) {
    let name = Self.name(for: source)
    for stream in streams.values where stream.name == name { stream.file?.save() }
    guard
      let file = StreamFile(in: directory.appending(path: name, directoryHint: .isDirectory)),
      file.missing.map({ file.record.length - $0.count >= Self.smallestCopy }) ?? true
    else { return }
    do {
      try destination.deletingLastPathComponent().createDirectoryExcludedFromBackup()
      try FileManager.default.copyItem(at: file.directory, to: destination)
    } catch {
      Self.log.error("Could not copy a stream: \(error.localizedDescription)")
      try? FileManager.default.removeItem(at: destination)
    }
  }

  private func close(named name: String) {
    for (id, stream) in streams where stream.name == name {
      streams[id] = nil
      stop(stream)
    }
  }

  private func stop(_ stream: OpenStream) {
    for load in stream.loads.values { load.cancel() }
    stream.file?.close()
  }

  // MARK: Answering the player

  fileprivate func start(_ request: AVAssetResourceLoadingRequest, of id: UUID) {
    let key = ObjectIdentifier(request)
    streams[id]?.loads[key] = Task {
      do {
        try await answer(request, of: id)
        if !Task.isCancelled { request.finishLoading() }
      } catch {
        if !Task.isCancelled {
          Self.log.error("Could not load a stream: \(error.localizedDescription)")
          request.finishLoading(with: error)
          streams[id]?.failure = error
          streams[id]?.onFailure(id)
        }
      }
      streams[id]?.loads[key] = nil
      streams[id]?.file?.save()
    }
  }

  fileprivate func cancel(_ request: ObjectIdentifier, of id: UUID) {
    streams[id]?.loads.removeValue(forKey: request)?.cancel()
  }

  /// Gives the player what it asked for, part by part: what's kept, and what isn't from the
  /// publisher. A connection lost once some of the media is here is waited out, since the
  /// player doesn't ask again for a part that failed.
  private func answer(_ request: AVAssetResourceLoadingRequest, of id: UUID) async throws {
    guard let data = request.dataRequest else { return }
    // Half of what may load, so when the player first asks for the start, there's some left for
    // where it will play from.
    var allowance = streams[id]?.allowance.map { $0 / 2 }
    if let allowance { streams[id]?.allowance? -= allowance }
    defer { if let allowance { streams[id]?.allowance? += allowance } }
    var failures = 0
    while true {
      try Task.checkCancellation()
      let offset = Int(data.currentOffset)
      let file = streams[id]?.file
      var end = Int(data.requestedOffset) + data.requestedLength
      if let file {
        try describe(file, to: request)
        let length = file.record.length
        end = data.requestsAllDataToEndOfResource ? length : min(length, end)
        guard offset < end else { return }
        if let part = file.part(from: offset) {
          try await give(part.lowerBound..<min(part.upperBound, end), of: file, to: data)
          continue
        }
        end = min(file.gapEnd(from: offset), end)
      }
      if let allowance {
        // The player waits for more until the stream is closed.
        while allowance <= 0 { try await Task.sleep(for: .seconds(60)) }
        end = min(end, offset + allowance)
      }
      do {
        defer { allowance = allowance.map { $0 - (Int(data.currentOffset) - offset) } }
        try await load(offset..<end, for: request, of: id)
      } catch let error as URLError
        // The stream gets its file with the first response, after `file` was read.
        where streams[id]?.file != nil && error.networkUnavailableReason != .constrained
      {
        try Task.checkCancellation()
        failures = Int(data.currentOffset) > offset ? 0 : failures + 1
        // The place redirects led to may have expired.
        if let stream = streams[id] { stream.file?.record.location = stream.source }
        Self.log.info("Waiting to load a stream: \(error.localizedDescription)")
        let trouble = error.code == .badServerResponse ? Trouble.publisher : .connection
        report(trouble, of: id)
        // The first try again is at once, as after the app was suspended.
        guard failures > 1 else { continue }
        let delay =
          switch trouble {
          case .connection: min(failures - 1, Self.longestRetryDelay)
          case .publisher: min(1 << min(failures - 2, 8), Self.longestErrorDelay)
          }
        try await Task.sleep(for: .seconds(delay))
      }
    }
  }

  private func report(_ trouble: Trouble?, of id: UUID) {
    guard let stream = streams[id], stream.trouble != trouble else { return }
    streams[id]?.trouble = trouble
    stream.onTrouble(id, trouble)
  }

  private func describe(_ file: StreamFile, to request: AVAssetResourceLoadingRequest) throws {
    guard let information = request.contentInformationRequest else { return }
    guard let type = UTType(filenameExtension: file.record.fileExtension)?.identifier,
      information.allowedContentTypes?.contains(type) != false
    else { throw Failure.unsupported }
    information.contentType = type
    information.contentLength = Int64(file.record.length)
    information.isByteRangeAccessSupported = true
  }

  /// Gives the player a kept part, in pieces it can stop between.
  private func give(
    _ part: Range<Int>, of file: StreamFile, to data: AVAssetResourceLoadingDataRequest
  ) async throws {
    let media = try file.map()
    for start in stride(from: part.lowerBound, to: part.upperBound, by: Self.pieceSize) {
      try Task.checkCancellation()
      data.respond(with: media[start..<min(start + Self.pieceSize, part.upperBound)])
      await Task.yield()
    }
  }

  // MARK: Loading from the publisher

  /// Loads a part from the publisher, giving it to the player and keeping it as it arrives.
  private func load(
    _ part: Range<Int>, for request: AVAssetResourceLoadingRequest, of id: UUID
  ) async throws {
    guard let stream = streams[id], let data = request.dataRequest else {
      throw CancellationError()
    }
    let address = stream.file?.record.location ?? stream.source
    var publisherRequest = URLRequest(url: address)
    publisherRequest.setValue(
      "bytes=\(part.lowerBound)-\(part.upperBound - 1)", forHTTPHeaderField: "Range")
    publisherRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    publisherRequest.allowsConstrainedNetworkAccess = stream.allowance == nil

    var offset = part.lowerBound
    for try await event in StreamTransfer.events(of: session.dataTask(with: publisherRequest)) {
      guard let stream = streams[id] else { throw CancellationError() }
      switch event {
      case .response(let response):
        // The player takes no media before it knows what it is.
        try describe(accept(response, asked: address, for: stream, id: id), to: request)
      case .data(let received):
        guard let file = stream.file else { throw Failure.unsupported }
        let piece = received.prefix(part.upperBound - offset)
        guard !piece.isEmpty else { return }
        // A full disk doesn't stop playback.
        try? file.write(piece, at: offset)
        data.respond(with: piece)
        offset += piece.count
        report(nil, of: id)
      }
    }
    try Task.checkCancellation()
    if offset < part.upperBound { throw URLError(.networkConnectionLost) }
  }

  /// Checks that a response is part of the stream's media, and returns the file to keep it in.
  private func accept(
    _ response: HTTPURLResponse, asked address: URL, for stream: OpenStream, id: UUID
  ) throws -> StreamFile {
    let received = StreamFile.Record(
      response, from: stream.source, listedType: stream.listedType)
    if let file = stream.file {
      guard let received else {
        // The place redirects led to no longer has it, though the publisher may, or the server
        // is busy.
        let mayRecover =
          address != stream.source || response.statusCode == 429 || response.statusCode >= 500
        throw mayRecover ? URLError(.badServerResponse) : Failure.changed
      }
      guard received.isSameMedia(as: file.record) else { throw Failure.changed }
      file.record.location = received.location
      return file
    }
    guard let received else { throw Failure.unsupported }
    let file = try StreamFile(
      in: directory.appending(path: stream.name, directoryHint: .isDirectory), for: received)
    streams[id]?.file = file
    return file
  }

  // MARK: Storage

  /// Removes what was streamed longest ago, beyond the space streams may take.
  private func trim(keeping name: String) {
    let keys: Set<URLResourceKey> = [.contentModificationDateKey]
    let newestFirst = contents().map { directory in
      let used = try? directory.resourceValues(forKeys: keys).contentModificationDate
      return (directory: directory, used: used ?? .distantPast)
    }.sorted { $0.used > $1.used }
    var total = 0
    for (directory, _) in newestFirst {
      total += Self.size(of: directory)
      if total > limit, directory.lastPathComponent != name,
        !streams.values.contains(where: { $0.name == directory.lastPathComponent })
      {
        try? FileManager.default.removeItem(at: directory)
      }
    }
  }

  private func contents() -> [URL] {
    (try? FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
  }

  private func markUsed(_ directory: URL) {
    var directory = directory
    var values = URLResourceValues()
    values.contentModificationDate = .now
    try? directory.setResourceValues(values)
  }

  /// The space a stream takes, without the gaps in its media.
  private static func size(of directory: URL) -> Int {
    let files = try? FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
    return (files ?? []).reduce(0) { size, file in
      let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey])
      return size + (values?.totalFileAllocatedSize ?? 0)
    }
  }

  /// The same for an address signed anew, as some feeds' are each time they load.
  private static func name(for source: URL) -> String {
    PodcastURL.digest(TranscriptMediaEdition(audioURL: source, duration: nil).key)
  }

  /// An address the player can't load itself, so it asks the cache.
  private static func playerURL(for source: URL) -> URL {
    var components = URLComponents(url: source, resolvingAgainstBaseURL: false)
    components?.scheme = scheme
    return components?.url ?? source
  }
}

/// Passes the player's requests for a stream on to the cache, on the cache's queue.
private final class StreamRequests: NSObject, AVAssetResourceLoaderDelegate, Sendable {
  private weak let cache: StreamCache?
  private let stream: UUID

  init(cache: StreamCache, stream: UUID) {
    self.cache = cache
    self.stream = stream
  }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
  ) -> Bool {
    cache?.assumeIsolated { $0.start(loadingRequest, of: stream) }
    return cache != nil
  }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest
  ) {
    let request = ObjectIdentifier(loadingRequest)
    cache?.assumeIsolated { $0.cancel(request, of: stream) }
  }
}

/// A request to the publisher, followed over HTTPS only, as the session delivers it.
private final class StreamTransfer: NSObject, URLSessionDataDelegate, Sendable {
  enum Event: Sendable {
    case response(HTTPURLResponse)
    case data(Data)
  }

  private let continuation: AsyncThrowingStream<Event, any Error>.Continuation

  private init(_ continuation: AsyncThrowingStream<Event, any Error>.Continuation) {
    self.continuation = continuation
  }

  /// Runs a task, which stops once nobody waits for its events.
  static func events(of task: URLSessionDataTask) -> AsyncThrowingStream<Event, any Error> {
    AsyncThrowingStream { continuation in
      task.delegate = StreamTransfer(continuation)
      continuation.onTermination = { _ in task.cancel() }
      task.resume()
    }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
  ) async -> URLRequest? {
    request.url.map(PodcastURL.isPublicHTTPS) == true ? request : nil
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse
  ) async -> URLSession.ResponseDisposition {
    guard let response = response as? HTTPURLResponse else { return .cancel }
    continuation.yield(.response(response))
    return .allow
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    continuation.yield(.data(data))
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
  ) {
    continuation.finish(throwing: error)
  }
}
