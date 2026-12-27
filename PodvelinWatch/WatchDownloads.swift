import Foundation
import OSLog
import Observation
import Synchronization

/// Downloads the listed episodes to the watch, in the background, and removes them once they're
/// no longer listed.
@MainActor
@Observable
final class WatchDownloads {
  enum State: Equatable {
    case none
    /// How much has arrived, once that's known.
    case downloading(Double?)
    case available
    case failed
  }

  nonisolated static let sessionIdentifier = AppIdentifier.scoped("downloads")
  /// How many of the listed episodes download by themselves.
  private static let automaticLimit = 8

  /// The files by the name their episode gives them.
  private var files: [String: URL] = [:]
  private var transfers: [String: Double?] = [:]
  private var failures = Set<String>()
  @ObservationIgnored private let transfer: Transfer
  @ObservationIgnored private let session: URLSession
  /// Transfers from before this launch are known once this ends.
  @ObservationIgnored private var restoring: Task<Void, Never>?

  init(directory: URL) {
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    transfer = Transfer(directory: directory)
    let configuration = URLSessionConfiguration.background(
      withIdentifier: Self.sessionIdentifier)
    configuration.sessionSendsLaunchEvents = true
    session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)
    let stored =
      (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))
      ?? []
    files = Dictionary(
      stored.map { ($0.deletingPathExtension().lastPathComponent, $0) },
      uniquingKeysWith: { first, _ in first })
    transfer.onEvent.withLock { $0 = { [weak self] name, event in self?.handle(event, of: name) } }
    restoring = Task { [weak self, session] in
      let names = await session.allTasks.compactMap { $0.taskDescription.flatMap(Label.init)?.name }
      guard let self else { return }
      for name in names where files[name] == nil && transfers[name] == nil {
        transfers.updateValue(nil, forKey: name)
      }
    }
  }

  func file(for episode: WatchEpisode) -> URL? { files[Label(episode).name] }

  func state(of episode: WatchEpisode) -> State {
    let name = Label(episode).name
    if files[name] != nil { return .available }
    if let progress = transfers[name] { return .downloading(progress) }
    return failures.contains(name) ? .failed : .none
  }

  /// Downloads the first listed episodes, and removes what's no longer listed, except the
  /// episodes to keep.
  func update(for episodes: [WatchEpisode], keeping kept: [String]) {
    Task {
      await restoring?.value
      let listed = Set(episodes.map { Label($0).name } + kept.map(PodcastURL.digest))
      for (name, file) in files where !listed.contains(name) {
        try? FileManager.default.removeItem(at: file)
        files[name] = nil
      }
      for task in await session.allTasks {
        guard let name = task.taskDescription.flatMap(Label.init)?.name, !listed.contains(name)
        else { continue }
        task.cancel()
      }
      for episode in episodes.prefix(Self.automaticLimit) where state(of: episode) == .none {
        download(episode, requested: false)
      }
    }
  }

  /// One you ask for also downloads over cellular.
  func download(_ episode: WatchEpisode, requested: Bool) {
    let label = Label(episode)
    guard files[label.name] == nil, transfers[label.name] == nil else { return }
    var request = URLRequest(url: episode.audioURL)
    request.allowsCellularAccess = requested
    let task = session.downloadTask(with: request)
    task.taskDescription = label.description
    failures.remove(label.name)
    transfers.updateValue(nil, forKey: label.name)
    task.resume()
  }

  func retryFailures() { failures = [] }

  /// Waits for what the system launched the app for to be handled.
  func finishBackgroundEvents() async {
    for await _ in transfer.finishedEvents { return }
  }

  private func handle(_ event: Transfer.Event, of name: String) {
    switch event {
    case .progress(let fraction):
      guard files[name] == nil else { return }
      transfers.updateValue(fraction, forKey: name)
    case .finished(let file):
      transfers.removeValue(forKey: name)
      files[name] = file
    case .failed(let wasCancelled):
      transfers.removeValue(forKey: name)
      if !wasCancelled { failures.insert(name) }
    }
  }
}

/// What a transfer keeps to know its episode by when the app is launched again.
private struct Label: Codable, CustomStringConvertible {
  let name: String
  let listedType: String?

  init(_ episode: WatchEpisode) {
    name = PodcastURL.digest(episode.id)
    listedType = episode.audioMediaType
  }

  init?(_ description: String) {
    guard let label = try? JSONDecoder().decode(Self.self, from: Data(description.utf8)) else {
      return nil
    }
    self = label
  }

  var description: String {
    (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
  }
}

/// Follows the transfers off the main thread, where each file must be moved before the system
/// removes it.
private final class Transfer: NSObject, URLSessionDownloadDelegate, Sendable {
  enum Event: Sendable {
    case progress(Double?)
    case finished(URL)
    case failed(wasCancelled: Bool)
  }

  private static let log = Logger(category: "Downloads")

  let onEvent = Mutex<(@MainActor @Sendable (String, Event) -> Void)?>(nil)
  let finishedEvents: AsyncStream<Void>
  private let finished: AsyncStream<Void>.Continuation
  private let directory: URL
  private let reported = Mutex<[Int: Double]>([:])

  init(directory: URL) {
    self.directory = directory
    (finishedEvents, finished) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
  }

  private func send(_ event: Event, of name: String) {
    guard let onEvent = onEvent.withLock({ $0 }) else { return }
    Task { @MainActor in onEvent(name, event) }
  }

  func urlSession(
    _ session: URLSession, downloadTask task: URLSessionDownloadTask,
    didWriteData _: Int64, totalBytesWritten written: Int64,
    totalBytesExpectedToWrite expected: Int64
  ) {
    guard expected > 0, let label = task.taskDescription.flatMap(Label.init) else { return }
    let fraction = Double(written) / Double(expected)
    // A row shows whole percents.
    let isNews = reported.withLock { reported in
      guard fraction - (reported[task.taskIdentifier] ?? 0) >= 0.01 else { return false }
      reported[task.taskIdentifier] = fraction
      return true
    }
    if isNews { send(.progress(fraction), of: label.name) }
  }

  func urlSession(
    _ session: URLSession, downloadTask task: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    guard let label = task.taskDescription.flatMap(Label.init) else { return }
    guard let response = task.response as? HTTPURLResponse, response.statusCode == 200,
      !response.isText, let source = task.originalRequest?.url
    else { return send(.failed(wasCancelled: false), of: label.name) }
    let type = response.mediaFileExtension(listedType: label.listedType, source: source)
    let file = directory.appending(path: "\(label.name).\(type)")
    do {
      try? FileManager.default.removeItem(at: file)
      try FileManager.default.moveItem(at: location, to: file)
      send(.finished(file), of: label.name)
    } catch {
      Self.log.error("Could not keep a download: \(error.localizedDescription)")
      send(.failed(wasCancelled: false), of: label.name)
    }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
  ) {
    reported.withLock { $0[task.taskIdentifier] = nil }
    guard let error, let label = task.taskDescription.flatMap(Label.init) else { return }
    let wasCancelled = (error as? URLError)?.code == .cancelled
    if !wasCancelled { Self.log.error("A download failed: \(error.localizedDescription)") }
    send(.failed(wasCancelled: wasCancelled), of: label.name)
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    finished.yield()
  }
}
