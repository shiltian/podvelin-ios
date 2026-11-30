import AVFoundation
import Foundation
import OSLog
import Observation
import UniformTypeIdentifiers

struct EpisodeDownload: Codable, Identifiable, Sendable {
  enum Status: Codable, Equatable, Sendable {
    case transferring
    case available
    case failed(String)
  }

  let id: UUID
  let episode: PodcastEpisode
  let requestedAt: Date
  var status: Status
  fileprivate var automatic: Bool?
  fileprivate var file: DownloadFile?

  var isAutomatic: Bool { automatic == true }
}

private enum DownloadFile: Codable, Hashable, Sendable {
  case media(String)
  case stream(String)
}

@MainActor
@Observable
final class DownloadStore {
  private struct Index: Codable, Sendable {
    var version = 1
    var records = [String: EpisodeDownload]()
    var skippedAutomaticDownloads: Set<PodcastEpisode.ID>?
    var pendingFileRemovals: Set<DownloadFile>?
  }

  private let directory: URL
  private var index = Index()
  private(set) var storageError: String?
  private var isLoaded = false
  @ObservationIgnored var onAutomaticSlotReleased: (() -> Void)?
  @ObservationIgnored private let operations = StoreOperations()
  @ObservationIgnored private var tasks: [UUID: URLSessionTask] = [:]
  @ObservationIgnored private var validations: [UUID: (Task<Void, Never>, String?)] = [:]
  @ObservationIgnored private var unavailableFiles = Set<UUID>()
  @ObservationIgnored private var completions: [String: () -> Void] = [:]
  @ObservationIgnored private var finishedSessions: Set<String> = []
  @ObservationIgnored private var reconciling = false
  @ObservationIgnored private lazy var delegate = TransferDelegate(store: self)
  @ObservationIgnored private lazy var mediaSession = URLSession(
    configuration: configuration(Self.mediaSessionID),
    delegate: delegate,
    delegateQueue: .main
  )
  @ObservationIgnored private lazy var streamSession = AVAssetDownloadURLSession(
    configuration: configuration(Self.streamSessionID),
    assetDownloadDelegate: delegate,
    delegateQueue: .main
  )

  private static let mediaSessionID = "com.podvelin.Podvelin.media-downloads"
  private static let streamSessionID = "com.podvelin.Podvelin.hls-downloads"
  private static let automaticLimit = 4
  private static let log = Logger(subsystem: "com.podvelin.Podvelin", category: "Downloads")

  init(directory: URL) {
    self.directory = directory
  }

  func restore() async {
    guard !isLoaded else { return }
    _ = await operations.enqueue { await self.loadIfNeeded() }.result
  }

  private func loadIfNeeded() async {
    guard !isLoaded else { return }
    do {
      let saved = try await Self.loadIndex(from: directory)
      let missing = await Self.missingFiles(in: availableFiles(in: saved))
      index = saved
      if !missing.isEmpty { await markMissing(missing) }
    } catch {
      storageError = String(localized: "The download library could not be opened.")
    }
    isLoaded = true
    await cleanUpRemovedFiles()
  }

  @concurrent
  private nonisolated static func loadIndex(from directory: URL) async throws -> Index {
    var mediaDirectory = directory.appending(path: "Media", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try mediaDirectory.setResourceValues(values)

    let url = directory.appending(path: "downloads.json")
    do {
      let saved = try JSONDecoder().decode(Index.self, from: Data(contentsOf: url))
      guard saved.version == Index().version else { throw DownloadError.unreadableIndex }
      return saved
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return Index()
    }
  }

  var all: [EpisodeDownload] {
    index.records.values.sorted { $0.requestedAt > $1.requestedAt }
  }

  var count: Int { index.records.count }
  var hasAutomaticDownloads: Bool { index.records.values.contains(where: \.isAutomatic) }

  func episodeReferences(for showID: PodcastShow.ID) -> [PodcastEpisode] {
    Array(index.records.values.lazy.filter { $0.episode.showID == showID }.map(\.episode))
  }

  func hasDownloads(for showID: PodcastShow.ID) -> Bool {
    index.records.values.contains { $0.episode.showID == showID }
  }

  var hasAutomaticCapacity: Bool {
    let transferring = index.records.values.lazy.filter {
      $0.isAutomatic && $0.status == .transferring
    }
    return transferring.prefix(Self.automaticLimit).count < Self.automaticLimit
  }

  func canStartAutomatically(_ id: PodcastEpisode.ID, at date: Date) -> Bool {
    guard storageError == nil, index.skippedAutomaticDownloads?.contains(id) != true else {
      return false
    }
    guard let record = index.records[id] else { return true }
    guard record.isAutomatic, case .failed = record.status else { return false }
    // A bad enclosure should not consume a newly released slot on every refresh.
    return date.timeIntervalSince(record.requestedAt) >= 6 * 3_600
  }

  func download(for episode: PodcastEpisode) -> EpisodeDownload? {
    index.records[episode.id]
  }

  func isDownloaded(_ id: PodcastEpisode.ID) -> Bool {
    guard let record = index.records[id], record.status == .available else { return false }
    return record.file != nil && !unavailableFiles.contains(record.id)
  }

  func localURL(for episode: PodcastEpisode) -> URL? {
    guard let record = download(for: episode), record.status == .available,
      !unavailableFiles.contains(record.id), record.episode.audioURL == episode.audioURL,
      let file = record.file
    else { return nil }
    return existingURL(for: file)
  }

  func offlineEpisode(id: PodcastEpisode.ID) -> PodcastEpisode? {
    guard let record = index.records[id], localURL(for: record.episode) != nil else { return nil }
    return record.episode
  }

  func progress(for download: EpisodeDownload) -> Double? {
    guard let task = tasks[download.id], task.progress.totalUnitCount > 0 else { return nil }
    return min(max(task.progress.fractionCompleted, 0), 1)
  }

  func start(_ episode: PodcastEpisode, pinnedURL: @escaping @MainActor () -> URL?) async throws {
    try await operations.enqueue {
      await self.loadIfNeeded()
      try await self.startTransfer(episode, automatic: false, pinnedURL: pinnedURL())
    }.value
  }

  func startAutomatically(
    _ episode: PodcastEpisode, ifEligible: @escaping @MainActor () -> Bool
  ) async throws {
    try await operations.enqueue {
      await self.loadIfNeeded()
      guard self.hasAutomaticCapacity, self.canStartAutomatically(episode.id, at: .now),
        ifEligible()
      else { return }
      try await self.startTransfer(episode, automatic: true, pinnedURL: nil)
    }.value
  }

  private func startTransfer(_ episode: PodcastEpisode, automatic: Bool, pinnedURL: URL?)
    async throws
  {
    guard storageError == nil else { throw DownloadError.unreadableIndex }
    guard episode.audioURL.scheme?.lowercased() == "https", episode.audioURL.host != nil else {
      throw DownloadError.insecureSource
    }
    if var record = download(for: episode) {
      if record.status == .transferring || localURL(for: record.episode) != nil {
        if !automatic && record.isAutomatic {
          let freesSlot = record.status == .transferring
          record.automatic = nil
          try await save(record)
          if freesSlot { onAutomaticSlotReleased?() }
        }
        return
      }
      try await removeTransfer(record, pinnedURL: pinnedURL)
    }

    let record = EpisodeDownload(
      id: UUID(), episode: episode, requestedAt: Date(), status: .transferring,
      automatic: automatic ? true : nil
    )
    let mime = episode.audioMediaType?.lowercased() ?? ""
    let task: URLSessionTask
    if episode.audioURL.pathExtension.lowercased() == "m3u8" || mime.contains("mpegurl") {
      let asset = AVURLAsset(url: episode.audioURL)
      let config = AVAssetDownloadConfiguration(asset: asset, title: episode.title)
      task = streamSession.makeAssetDownloadTask(downloadConfiguration: config)
    } else {
      task = mediaSession.downloadTask(with: episode.audioURL)
    }
    task.taskDescription = record.id.uuidString

    do {
      try await save(record, clearingAutomaticSkip: !automatic)
    } catch {
      task.cancel()
      throw error
    }
    tasks[record.id] = task
    task.resume()
  }

  func remove(_ record: EpisodeDownload, pinnedURL: @escaping @MainActor () -> URL?) async throws {
    try await operations.enqueue {
      await self.loadIfNeeded()
      try await self.removeTransfer(record, pinnedURL: pinnedURL(), skipAutomatic: true)
    }.value
  }

  func removeDownloads(
    for showID: PodcastShow.ID, pendingAutomatic: Set<PodcastEpisode.ID>,
    pinnedURL: @escaping @MainActor () -> URL?
  ) async throws {
    try await operations.enqueue {
      await self.loadIfNeeded()
      guard self.storageError == nil else { throw DownloadError.unreadableIndex }
      let records = self.index.records.values.filter { $0.episode.showID == showID }
      try await self.removeTransfers(records, pinnedURL: pinnedURL, skipAutomatic: pendingAutomatic)
    }.value
  }

  private func removeTransfer(
    _ record: EpisodeDownload, pinnedURL: URL?, skipAutomatic: Bool = false
  ) async throws {
    guard storageError == nil else { throw DownloadError.unreadableIndex }
    guard let current = index.records[record.episode.id], current.id == record.id else { return }
    guard !isPinned(current, at: pinnedURL) else { throw DownloadError.inUse }
    try await commitRemoval([current], skipping: skipAutomatic ? [current.episode.id] : [])
  }

  func pruneAutomaticDownloads(
    pinnedURL: @escaping @MainActor () -> URL?,
    matching shouldRemove: @escaping @MainActor (EpisodeDownload) -> Bool
  ) async throws {
    try await operations.enqueue {
      guard self.storageError == nil else { return }
      let automatic = self.index.records.values.filter(\.isAutomatic)
      try await self.removeTransfers(automatic, pinnedURL: pinnedURL, matching: shouldRemove)
    }.value
  }

  private func removeTransfers(
    _ records: [EpisodeDownload], pinnedURL: () -> URL?,
    skipAutomatic: Set<PodcastEpisode.ID>? = nil,
    matching shouldRemove: (EpisodeDownload) -> Bool = { _ in true }
  ) async throws {
    let pinned = pinnedURL()
    let removed = records.filter { shouldRemove($0) && !isPinned($0, at: pinned) }
    let skipped = skipAutomatic?.union(removed.lazy.map(\.episode.id)) ?? []
    try await commitRemoval(removed, skipping: skipped)
  }

  private func isPinned(_ record: EpisodeDownload, at pinnedURL: URL?) -> Bool {
    guard let pinnedURL, let file = record.file.flatMap(fileURL) else { return false }
    return file.standardizedFileURL == pinnedURL.standardizedFileURL
  }

  private func commitRemoval(_ records: [EpisodeDownload], skipping skipped: Set<String>)
    async throws
  {
    guard !records.isEmpty || !skipped.isEmpty else { return }
    // Prevent new playback from acquiring these files while the index write is in flight.
    let reserved = Set(records.map(\.id)).subtracting(unavailableFiles)
    unavailableFiles.formUnion(reserved)
    defer { unavailableFiles.subtract(reserved) }

    var updated = index
    let files = records.compactMap(\.file)
    for record in records { updated.records.removeValue(forKey: record.episode.id) }
    if !skipped.isEmpty {
      updated.skippedAutomaticDownloads = (updated.skippedAutomaticDownloads ?? []).union(skipped)
    }
    if !files.isEmpty {
      updated.pendingFileRemovals = (updated.pendingFileRemovals ?? []).union(files)
    }
    try await commit(updated)
    for record in records { cancelTransfer(for: record) }
    await cleanUpRemovedFiles()
  }

  private func cleanUpRemovedFiles() async {
    guard let pending = index.pendingFileRemovals, !pending.isEmpty else { return }
    let referenced = Set(index.records.values.compactMap(\.file))
    let locations = pending.subtracting(referenced).map { ($0, fileURL(for: $0)) }
    let removed = await Self.removeFiles(at: locations)
    guard !removed.isEmpty else { return }
    var updated = index
    let remaining = pending.subtracting(removed)
    updated.pendingFileRemovals = remaining.isEmpty ? nil : remaining
    do {
      try await commit(updated)
    } catch {
      Self.log.debug("Download file cleanup will be checked again on the next reconciliation.")
    }
  }

  private func cancelTransfer(for record: EpisodeDownload) {
    tasks.removeValue(forKey: record.id)?.cancel()
    cancelValidation(for: record.id)
    if record.isAutomatic && record.status == .transferring { onAutomaticSlotReleased?() }
  }

  @concurrent
  private nonisolated static func removeFiles(at locations: [(DownloadFile, URL?)]) async
    -> Set<DownloadFile>
  {
    var removed = Set<DownloadFile>()
    for (file, url) in locations {
      if let url {
        do {
          try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError
          where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
        {
          // A prior attempt may have deleted the bytes before clearing the journal.
        } catch {
          continue
        }
      }
      removed.insert(file)
    }
    return removed
  }

  func invalidate(_ episode: PodcastEpisode, at failedURL: URL) {
    guard let record = download(for: episode), record.status == .available,
      record.episode.audioURL == episode.audioURL,
      record.file.flatMap(fileURL)?.standardizedFileURL == failedURL.standardizedFileURL,
      unavailableFiles.insert(record.id).inserted
    else { return }
    operations.enqueue {
      defer { self.unavailableFiles.remove(record.id) }
      guard let current = self.download(for: episode), current.id == record.id,
        current.status == .available
      else { return }
      self.cancelValidation(for: record.id)
      await self.fail(
        current, message: String(localized: "This download is unreadable. Download it again."))
    }
  }

  func reconnect(identifier: String, completion: @escaping () -> Void) {
    guard identifier == Self.mediaSessionID || identifier == Self.streamSessionID else {
      completion()
      return
    }
    completions[identifier] = completion
    Task {
      await restore()
      if identifier == Self.mediaSessionID {
        _ = mediaSession
      } else {
        _ = streamSession
      }
      finishBackgroundEvents(for: identifier)
    }
  }

  func reconcile() async {
    guard !reconciling else { return }
    reconciling = true
    defer { reconciling = false }
    await restore()
    guard storageError == nil else { return }

    // The stable task description associates unfinished transfers with the on-disk index.
    async let fileTasks = mediaSession.allTasks
    async let hlsTasks = streamSession.allTasks
    let liveTasks = await fileTasks + hlsTasks
    for task in liveTasks {
      guard let id = transferID(task), let record = record(with: id), record.status == .transferring
      else {
        task.cancel()
        continue
      }
      tasks[id] = task
      if task.state == .suspended { task.resume() }
    }

    let missing = await Self.missingFiles(in: availableFiles(in: index))
    _ = await operations.enqueue {
      if !missing.isEmpty { await self.markMissing(missing) }
      await self.cleanUpRemovedFiles()
    }.result

    // Give the session's pending delegate callbacks time to commit restored tasks before
    // treating a missing task as interrupted, such as after a user force-quits the app.
    try? await Task.sleep(for: .seconds(1))
    guard !Task.isCancelled else { return }
    let validation = try? await operations.enqueue {
      await self.restoreStagedTransfers()
    }.value
    for task in validation ?? [] { await task.value }
  }

  private func availableFiles(in index: Index) -> [(EpisodeDownload, URL?)] {
    index.records.values.compactMap { record in
      guard record.status == .available else { return nil }
      return (record, record.file.flatMap(fileURL))
    }
  }

  @concurrent
  private nonisolated static func missingFiles(in locations: [(EpisodeDownload, URL?)]) async
    -> [EpisodeDownload]
  {
    locations.compactMap { record, url in
      if let url, FileManager.default.fileExists(atPath: url.path) { return nil }
      return record
    }
  }

  private func markMissing(_ records: [EpisodeDownload]) async {
    var updated = index
    var ids = Set<UUID>()
    for record in records {
      guard var current = updated.records[record.episode.id], current.id == record.id,
        current.status == .available
      else { continue }
      current.status = .failed(String(localized: "The offline file is unavailable."))
      updated.records[record.episode.id] = current
      ids.insert(current.id)
    }
    guard !ids.isEmpty else { return }
    let reserved = ids.subtracting(unavailableFiles)
    unavailableFiles.formUnion(reserved)
    defer { unavailableFiles.subtract(reserved) }
    do { try await commit(updated) } catch {
      index = updated
      storageError = String(localized: "The download library could not be updated.")
    }
  }

  private func restoreStagedTransfers() async -> [Task<Void, Never>] {
    var validation: [Task<Void, Never>] = []
    for record in index.records.values
    where record.status == .transferring && tasks[record.id] == nil {
      if let task = validate(record) {
        validation.append(task)
      } else {
        await fail(record, message: String(localized: "The download was interrupted. Try again."))
      }
    }
    return validation
  }

  private var indexURL: URL { directory.appending(path: "downloads.json") }
  private var mediaDirectory: URL {
    directory.appending(path: "Media", directoryHint: .isDirectory)
  }

  private func configuration(_ identifier: String) -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
    configuration.sessionSendsLaunchEvents = true
    configuration.httpShouldSetCookies = false
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    return configuration
  }

  private func save(_ record: EpisodeDownload, clearingAutomaticSkip: Bool = false) async throws {
    var updated = index
    updated.records[record.episode.id] = record
    if clearingAutomaticSkip { updated.skippedAutomaticDownloads?.remove(record.episode.id) }
    try await commit(updated)
  }

  private func commit(_ updated: Index) async throws {
    try await Self.saveIndex(updated, at: indexURL)
    index = updated
  }

  @concurrent
  private nonisolated static func saveIndex(_ index: Index, at url: URL) async throws {
    try JSONEncoder().encode(index).write(to: url, options: .atomic)
  }

  fileprivate func stageMedia(_ task: URLSessionDownloadTask, temporaryURL: URL) {
    guard let id = transferID(task), let record = record(with: id), record.status == .transferring
    else {
      return
    }
    guard let response = task.response as? HTTPURLResponse,
      (200..<300).contains(response.statusCode),
      response.statusCode != 206, response.url?.scheme?.lowercased() == "https"
    else {
      rejectTransfer(
        id, message: String(localized: "The publisher could not provide the audio file."))
      return
    }
    let type = response.mimeType?.lowercased() ?? ""
    guard !type.hasPrefix("text/"), !type.contains("mpegurl"), type != "application/json" else {
      rejectTransfer(
        id,
        message: String(localized: "The publisher did not return a downloadable media file."))
      return
    }

    let extensions = [
      response.suggestedFilename.map { URL(fileURLWithPath: $0).pathExtension },
      response.mimeType.flatMap { UTType(mimeType: $0)?.preferredFilenameExtension },
      record.episode.audioURL.pathExtension,
    ]
    let supported = ["mp3", "m4a", "mp4", "m4v", "aac", "wav", "aiff", "caf", "flac", "mov", "mp2"]
    let ext = extensions.compactMap { $0?.lowercased() }.first { supported.contains($0) } ?? "media"
    let filename = "\(id.uuidString).\(ext)"
    let destination = mediaDirectory.appending(path: filename)

    do {
      let values = try temporaryURL.resourceValues(forKeys: [.fileSizeKey])
      guard let size = values.fileSize, size > 0 else { throw DownloadError.emptyFile }
      try FileManager.default.moveItem(at: temporaryURL, to: destination)
      operations.enqueue {
        do {
          guard try await self.rememberLocation(.media(filename), for: id) else {
            try? FileManager.default.removeItem(at: destination)
            return
          }
        } catch {
          try? FileManager.default.removeItem(at: destination)
          await self.failTransfer(
            id,
            message: String(
              localized: "The audio file could not be saved. Check available storage."))
        }
      }
    } catch {
      try? FileManager.default.removeItem(at: destination)
      rejectTransfer(
        id,
        message: String(localized: "The audio file could not be saved. Check available storage."))
    }
  }

  fileprivate func stageStream(_ task: AVAssetDownloadTask, location: URL) {
    guard let id = transferID(task), let relative = streamPath(location)
    else { return }
    operations.enqueue {
      do {
        _ = try await self.rememberLocation(.stream(relative), for: id)
      } catch {
        await self.failTransfer(
          id, message: String(localized: "The stream location could not be saved."))
        task.cancel()
      }
    }
  }

  private func rememberLocation(_ file: DownloadFile, for id: UUID) async throws -> Bool {
    guard var record = record(with: id), record.status == .transferring else { return false }
    record.file = file
    try await save(record)
    return true
  }

  private func rejectTransfer(_ id: UUID, message: String) {
    operations.enqueue { await self.failTransfer(id, message: message) }
  }

  private func failTransfer(_ id: UUID, message: String) async {
    guard let record = record(with: id), record.status == .transferring else { return }
    await fail(record, message: message)
  }

  fileprivate func completed(_ task: URLSessionTask, sessionID: String?, error: Error?) {
    guard let id = transferID(task) else { return }
    operations.enqueue { await self.completeTransfer(id, sessionID: sessionID, error: error) }
  }

  private func completeTransfer(_ id: UUID, sessionID: String?, error: Error?) async {
    tasks.removeValue(forKey: id)
    guard let record = record(with: id), record.status == .transferring else { return }
    if let error {
      let message =
        (error as? URLError)?.code == .cancelled
        ? String(localized: "The download was interrupted. Try again.")
        : String(
          localized: "The download could not finish. Check your connection and available storage.")
      await fail(record, message: message)
    } else if record.file.flatMap(existingURL) != nil {
      validate(record, sessionID: sessionID)
    } else {
      await fail(
        record,
        message: String(localized: "The publisher media could not be saved for offline playback."))
    }
  }

  fileprivate func finishedEvents(_ session: URLSession) {
    guard let identifier = session.configuration.identifier else { return }
    operations.enqueue {
      self.finishedSessions.insert(identifier)
      self.finishBackgroundEvents(for: identifier)
    }
  }

  private func finishBackgroundEvents(for sessionID: String) {
    guard finishedSessions.contains(sessionID),
      !validations.values.contains(where: { $0.1 == sessionID })
    else { return }
    finishedSessions.remove(sessionID)
    completions.removeValue(forKey: sessionID)?()
  }

  private func cancelValidation(for id: UUID) {
    guard let (task, sessionID) = validations.removeValue(forKey: id) else { return }
    task.cancel()
    if let sessionID { finishBackgroundEvents(for: sessionID) }
  }

  private func updateStatus(_ record: EpisodeDownload, status: EpisodeDownload.Status) async {
    var updated = record
    updated.status = status
    do {
      try await save(updated)
    } catch {
      if case .failed = status { index.records[record.episode.id] = updated }
      storageError = String(localized: "The download library could not be updated.")
    }
    if record.isAutomatic && record.status == .transferring { onAutomaticSlotReleased?() }
  }

  private func fail(_ record: EpisodeDownload, message: String) async {
    await updateStatus(record, status: .failed(message))
  }

  private func record(with id: UUID) -> EpisodeDownload? {
    index.records.values.first { $0.id == id }
  }

  private func transferID(_ task: URLSessionTask) -> UUID? {
    task.taskDescription.flatMap(UUID.init(uuidString:))
  }

  @discardableResult
  private func validate(_ record: EpisodeDownload, sessionID: String? = nil) -> Task<Void, Never>? {
    guard let file = record.file, let url = existingURL(for: file) else { return nil }
    if let (task, previousSession) = validations[record.id] {
      if previousSession == nil, let sessionID { validations[record.id] = (task, sessionID) }
      return task
    }
    let task = Task { [weak self] in
      let ready = await Self.isReady(file, url: url)
      guard !Task.isCancelled, let self else { return }
      _ = await self.operations.enqueue {
        await self.finishValidation(record, file: file, ready: ready)
      }.result
    }
    validations[record.id] = (task, sessionID)
    return task
  }

  private func finishValidation(_ record: EpisodeDownload, file: DownloadFile, ready: Bool) async {
    guard validations[record.id] != nil else { return }
    let sessionID = validations.removeValue(forKey: record.id)?.1
    defer { if let sessionID { finishBackgroundEvents(for: sessionID) } }
    guard let current = download(for: record.episode), current.id == record.id,
      current.file == file, current.status == .transferring
    else { return }
    if ready {
      await updateStatus(current, status: .available)
    } else {
      await fail(
        current, message: String(localized: "This download is unreadable. Download it again."))
    }
  }

  @concurrent
  private nonisolated static func isReady(_ file: DownloadFile, url: URL) async -> Bool {
    let asset = AVURLAsset(url: url)
    switch file {
    case .media:
      return (try? await asset.load(.isPlayable)) == true
    case .stream:
      return asset.assetCache?.isPlayableOffline == true
    }
  }

  private func existingURL(for file: DownloadFile) -> URL? {
    guard let url = fileURL(for: file), FileManager.default.fileExists(atPath: url.path)
    else { return nil }
    return url
  }

  private func fileURL(for file: DownloadFile) -> URL? {
    let url: URL
    switch file {
    case .media(let filename):
      guard !filename.contains("/"), !filename.hasPrefix(".") else { return nil }
      url = mediaDirectory.appending(path: filename)
    case .stream(let path):
      url = URL(fileURLWithPath: NSHomeDirectory()).appending(path: path).standardizedFileURL
      guard streamPath(url) == path else { return nil }
    }
    return url
  }

  private func streamPath(_ url: URL) -> String? {
    let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path + "/"
    let path = url.standardizedFileURL.path
    guard url.isFileURL, path.hasPrefix(home), url.pathExtension.lowercased() == "movpkg" else {
      return nil
    }
    return String(path.dropFirst(home.count))
  }
}

private enum DownloadError: LocalizedError {
  case unreadableIndex
  case insecureSource
  case emptyFile
  case inUse

  var errorDescription: String? {
    switch self {
    case .unreadableIndex: String(localized: "The download library is unavailable.")
    case .insecureSource: String(localized: "This episode does not have a secure download URL.")
    case .emptyFile: String(localized: "The publisher returned an empty file.")
    case .inUse: String(localized: "Play another episode before removing this download.")
    }
  }
}

@MainActor
private final class TransferDelegate: NSObject, URLSessionDownloadDelegate, AVAssetDownloadDelegate
{
  private weak var store: DownloadStore?

  init(store: DownloadStore) {
    self.store = store
  }

  // Both sessions are configured to deliver callbacks on OperationQueue.main. Keeping them
  // synchronous also lets the app move a temporary file before URLSession removes it.
  nonisolated func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    MainActor.assumeIsolated { store?.stageMedia(downloadTask, temporaryURL: location) }
  }

  nonisolated func urlSession(
    _ session: URLSession, assetDownloadTask: AVAssetDownloadTask, willDownloadTo location: URL
  ) {
    MainActor.assumeIsolated { store?.stageStream(assetDownloadTask, location: location) }
  }

  nonisolated func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
  ) {
    MainActor.assumeIsolated {
      store?.completed(task, sessionID: session.configuration.identifier, error: error)
    }
  }

  nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    MainActor.assumeIsolated { store?.finishedEvents(session) }
  }
}
