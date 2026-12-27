import AVFoundation
import Foundation
import Network
import OSLog
import Observation
import SwiftData

/// Transfers episode media for offline listening with background sessions. Each transfer's
/// state lives on its `Download` record, so status, file, and episode stay together.
@MainActor
final class DownloadManager {
  private static let mediaSessionID = AppIdentifier.scoped("media-downloads")
  private static let streamSessionID = AppIdentifier.scoped("hls-downloads")
  private static let automaticLimit = 4
  /// A failed automatic download isn't retried on every refresh.
  private static let automaticRetryDelay: TimeInterval = 6 * 3_600
  /// How long reconciliation waits for the system to deliver restored transfers.
  private static let interruptionGracePeriod = Duration.seconds(1)
  private nonisolated static let log = Logger(category: "Downloads")

  private let context: ModelContext
  private let mediaDirectory: URL
  /// Copies of what episodes streamed, each in a directory named for the download it's part of.
  private let partialDirectory: URL
  private let streams: StreamCache?
  private let network = AutomaticDownloadNetwork()
  /// False when the store couldn't be opened and this session's records are temporary. The
  /// files and transfers then belong to records this session can't see.
  private let ownsFiles: Bool
  var onAutomaticSlotReleased: (() -> Void)?
  private var tasks: [UUID: URLSessionTask] = [:]
  private var validations: [UUID: (task: Task<Void, Never>, session: String?)] =
    [:]
  /// Downloads whose streams are being copied.
  private var copying: Set<UUID> = []
  /// Downloads whose streams turned out not to be part of what the publisher gives now.
  private var mismatched: Set<UUID> = []
  private var completions: [String: () -> Void] = [:]
  private var finishedSessions: Set<String> = []
  /// Transfers reconciliation took to be interrupted. One whose events arrive later was only
  /// late, and its file is kept.
  private var presumedInterrupted: Set<UUID> = []
  private var reconciling = false
  private var interruptionCheck: Task<Void, Never>?
  private lazy var delegate = TransferDelegate(manager: self)
  private lazy var mediaSession = URLSession(
    configuration: Self.configuration(Self.mediaSessionID), delegate: delegate,
    delegateQueue: .main)
  private lazy var streamSession = AVAssetDownloadURLSession(
    configuration: Self.configuration(Self.streamSessionID), assetDownloadDelegate: delegate,
    delegateQueue: .main)

  init(
    context: ModelContext, directory: URL, streams: StreamCache? = nil, ownsFiles: Bool = true
  ) {
    self.context = context
    self.streams = streams
    mediaDirectory = directory.appending(path: "Media", directoryHint: .isDirectory)
    partialDirectory = directory.appending(path: "Partial", directoryHint: .isDirectory)
    self.ownsFiles = ownsFiles
  }

  // MARK: State

  var hasAutomaticDownloads: Bool {
    let descriptor = FetchDescriptor<Download>(predicate: #Predicate { $0.isAutomatic })
    return ((try? context.fetchCount(descriptor)) ?? 0) > 0
  }

  func hasDownloads(of show: Show) -> Bool {
    ((try? context.fetchCount(Download.ofShow(show.id))) ?? 0) > 0
  }

  var hasAutomaticCapacity: Bool {
    let transferring = Download.Status.transferring
    let descriptor = FetchDescriptor<Download>(
      predicate: #Predicate { $0.isAutomatic && $0.status == transferring })
    return ((try? context.fetchCount(descriptor)) ?? 0) < Self.automaticLimit
  }

  func canStartAutomatically(_ episode: Episode, at date: Date) -> Bool {
    guard !episode.skipsAutomaticDownload else { return false }
    guard let download = episode.download else { return true }
    guard download.isAutomatic, download.status == .failed else { return false }
    return date.timeIntervalSince(download.requestedAt) >= Self.automaticRetryDelay
  }

  /// The local file to play, when the episode is downloaded.
  func localURL(for episode: Episode) -> URL? {
    guard let download = episode.download, download.status == .available,
      let file = download.file
    else { return nil }
    return url(for: file)
  }

  func progress(for download: Download) -> Double? {
    guard let task = tasks[download.id], task.progress.totalUnitCount > 0 else { return nil }
    return min(max(task.progress.fractionCompleted, 0), 1)
  }

  /// Whether an automatic download waits for another network than the one there is, and why.
  /// Downloading it yourself uses this one.
  func networkWait(of download: Download) -> NetworkWait? {
    guard download.isAutomatic, download.status == .transferring, download.file == nil
    else { return nil }
    return network.wait
  }

  // MARK: Starting and removing

  func start(_ episode: Episode, automatic: Bool = false, pinned: URL?) throws {
    guard ownsFiles else { throw DownloadError.libraryUnavailable }
    guard episode.hasSecureAudio else { throw DownloadError.insecureSource }
    if let existing = episode.download {
      // Only a failed download starts over, or an automatic one you don't wait for another
      // network for; others are already here or on their way.
      guard existing.status == .failed || (!automatic && networkWait(of: existing) != nil)
      else { return }
      try remove(existing, pinned: pinned, skippingAutomatic: false)
    }
    let download = Download(episode: episode, isAutomatic: automatic)
    try commit {
      if !automatic { episode.skipsAutomaticDownload = false }
      context.insert(download)
    }
    if episode.keepsStream, let streams, streams.mayKeep(episode.audioURL) {
      startFromStream(download, of: episode, in: streams)
    } else {
      transfer(episode, for: download)
    }
  }

  /// Downloads only what an episode hasn't streamed.
  private func startFromStream(
    _ download: Download, of episode: Episode, in streams: StreamCache
  ) {
    let id = download.id
    let source = episode.audioURL
    let partial = partial(of: id)
    copying.insert(id)
    Task {
      await streams.copy(source, to: partial)
      copying.remove(id)
      guard let download = transferringDownload(id: id), let episode = download.episode else {
        await Self.removeFiles([partial])
        return
      }
      transfer(episode, for: download)
    }
  }

  /// Transfers an episode's media, or what's missing from the copy of its stream.
  private func transfer(_ episode: Episode, for download: Download) {
    let streamed = StreamFile(in: partial(of: download.id))
    if let streamed, streamed.missing == nil {
      download.file = .media("\(download.id.uuidString).\(streamed.record.fileExtension)")
      try? save()
      validate(download)
      return
    }
    let task = makeTask(for: episode, automatic: download.isAutomatic, continuing: streamed)
    task.taskDescription = download.id.uuidString
    tasks[download.id] = task
    task.resume()
  }

  private func partial(of id: UUID) -> URL {
    partialDirectory.appending(path: id.uuidString, directoryHint: .isDirectory)
  }

  func startAutomatically(_ episode: Episode) throws {
    guard ownsFiles, hasAutomaticCapacity, canStartAutomatically(episode, at: .now) else {
      return
    }
    try start(episode, automatic: true, pinned: nil)
  }

  /// Removes a download or cancels its transfer. Automation then leaves the episode alone.
  func remove(_ download: Download, pinned: URL?) throws {
    try remove(download, pinned: pinned, skippingAutomatic: true)
  }

  /// Removes a show's downloads except the one playing. Automation then leaves their episodes
  /// and the planned ones alone.
  func removeDownloads(for show: Show, planned: [Episode], pinned: URL?) throws {
    let downloads = try context.fetch(Download.ofShow(show.id)).filter { !isPinned($0, at: pinned) }
    try discard(downloads, skippingAutomatic: true, planned: planned)
  }

  /// Removes automatic downloads that no longer meet their show's rules. The episodes stay
  /// eligible, so they download again if the rules change back.
  func pruneAutomatic(pinned: URL?, where shouldRemove: (Download) -> Bool) throws {
    let descriptor = FetchDescriptor<Download>(predicate: #Predicate { $0.isAutomatic })
    let removed = try context.fetch(descriptor).filter {
      !isPinned($0, at: pinned) && shouldRemove($0)
    }
    try discard(removed, skippingAutomatic: false)
  }

  /// Marks a download unreadable after playback couldn't open it.
  func invalidate(_ episode: Episode, at failedURL: URL) {
    guard let download = episode.download, download.status == .available,
      let file = download.file,
      url(for: file)?.standardizedFileURL == failedURL.standardizedFileURL
    else { return }
    fail(download, String(localized: "This download is unreadable. Download it again."))
  }

  private func remove(_ download: Download, pinned: URL?, skippingAutomatic: Bool) throws {
    guard !isPinned(download, at: pinned) else { throw DownloadError.inUse }
    try discard([download], skippingAutomatic: skippingAutomatic)
  }

  /// Deletes download records, then their transfers and files once the deletion is saved. A
  /// deletion that can't be saved is undone, and the records keep their transfers and files.
  /// Automation skips the planned episodes as part of it.
  private func discard(
    _ downloads: [Download], skippingAutomatic: Bool, planned: [Episode] = []
  ) throws {
    guard !downloads.isEmpty || !planned.isEmpty else { return }
    let ids = downloads.map(\.id)
    let files = downloads.compactMap { $0.file.flatMap(url(for:)) } + ids.map(partial(of:))
    let releasesSlot = downloads.contains { $0.isAutomatic && $0.status == .transferring }
    try commit {
      for episode in planned { episode.skipsAutomaticDownload = true }
      for download in downloads {
        if skippingAutomatic { download.episode?.skipsAutomaticDownload = true }
        context.delete(download)
      }
    }
    for id in ids {
      tasks.removeValue(forKey: id)?.cancel()
      cancelValidation(for: id)
      presumedInterrupted.remove(id)
    }
    if releasesSlot { onAutomaticSlotReleased?() }
    Task(priority: .utility) { await Self.removeFiles(files) }
  }

  private func isPinned(_ download: Download, at pinned: URL?) -> Bool {
    guard let pinned, let file = download.file, let url = url(for: file) else { return false }
    return url.standardizedFileURL == pinned.standardizedFileURL
  }

  /// A transfer of an episode's media. Automatic downloads wait for a network that isn't
  /// cellular or in Low Data Mode; one you start uses any network.
  private func makeTask(
    for episode: Episode, automatic: Bool, continuing streamed: StreamFile? = nil
  ) -> URLSessionTask {
    let anyNetwork = !automatic
    if episode.isHLS {
      let asset = AVURLAsset(
        url: episode.audioURL,
        options: [
          AVURLAssetAllowsExpensiveNetworkAccessKey: anyNetwork,
          AVURLAssetAllowsConstrainedNetworkAccessKey: anyNetwork,
        ])
      let configuration = AVAssetDownloadConfiguration(asset: asset, title: episode.title)
      return streamSession.makeAssetDownloadTask(downloadConfiguration: configuration)
    }
    var request = URLRequest(url: episode.audioURL)
    request.allowsExpensiveNetworkAccess = anyNetwork
    request.allowsConstrainedNetworkAccess = anyNetwork
    if let streamed, let missing = streamed.missing {
      request.url = streamed.record.location
      request.setValue(
        "bytes=\(missing.lowerBound)-\(missing.upperBound - 1)", forHTTPHeaderField: "Range")
      request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      // Other media is sent whole.
      request.setValue(streamed.record.validator, forHTTPHeaderField: "If-Range")
    }
    return mediaSession.downloadTask(with: request)
  }

  // MARK: Reconciling

  /// Reconnects to the system's background sessions when they wake the app. With a
  /// temporary store the sessions stay disconnected, and no transfer starts: a transfer the
  /// durable store records would finish here with no record to keep its file. The system
  /// holds finished transfers until a session connects once the store opens again.
  func reconnect(identifier: String, completion: @escaping () -> Void) {
    guard ownsFiles, identifier == Self.mediaSessionID || identifier == Self.streamSessionID
    else {
      completion()
      return
    }
    completions[identifier] = completion
    // Creating the session reconnects it to the system's transfers.
    if identifier == Self.mediaSessionID {
      _ = mediaSession
    } else {
      _ = streamSession
    }
    finishBackgroundEvents(for: identifier)
  }

  /// Matches live transfers to their records, marks files that disappeared, and removes
  /// files no record refers to. Transfers and files are only canceled or deleted against a
  /// complete list of records from the durable store. It returns once transfers are matched,
  /// so work after it that removes downloads also stops their transfers, and marks downloads
  /// whose transfers didn't come back a moment later.
  func reconcile() async {
    guard ownsFiles, !reconciling else { return }
    reconciling = true
    defer { reconciling = false }

    async let fileTasks = mediaSession.allTasks
    async let streamTasks = streamSession.allTasks
    let transfers = await fileTasks + streamTasks
    guard let downloads = inventory() else { return }
    let records = Dictionary(downloads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    for task in transfers {
      guard let id = transferID(task), let download = records[id],
        download.status == .transferring
      else {
        task.cancel()
        continue
      }
      tasks[id] = task
      if task.state == .suspended { task.resume() }
    }

    let available = downloads.filter { $0.status == .available }
    let locations = available.map { ($0.id, $0.file.flatMap(url(for:))) }
    let missing = await Self.missingFiles(locations)
    for download in available where !download.isDeleted && missing.contains(download.id) {
      download.status = .failed
      download.failureReason = String(localized: "The offline file is unavailable.")
    }
    await removeFiles(notReferencedAmong: Self.files(in: mediaDirectory))
    await removePartials(among: Self.files(in: partialDirectory))
    try? save()

    // Pending delegate callbacks get a moment to deliver restored tasks before a missing task
    // is taken as interrupted, as happens after a force quit. A callback that comes later
    // still restores the download.
    interruptionCheck?.cancel()
    interruptionCheck = Task { [weak self] in
      try? await Task.sleep(for: Self.interruptionGracePeriod)
      guard !Task.isCancelled else { return }
      self?.markInterruptedTransfers()
    }
  }

  private func markInterruptedTransfers() {
    guard let current = inventory() else { return }
    for download in current
    where download.status == .transferring && tasks[download.id] == nil
      && !copying.contains(download.id)
    {
      if validate(download) == nil {
        presumedInterrupted.insert(download.id)
        fail(download, String(localized: "The download was interrupted. Try again."))
      }
    }
    try? save()
  }

  /// Removes listed files that no record refers to. The records are read after the files
  /// were listed: a transfer that finishes meanwhile moves its file into place and records
  /// it in one step on the main thread, so any file the listing saw is recorded by now.
  func removeFiles(notReferencedAmong files: [URL]) async {
    guard let downloads = inventory() else { return }
    let referenced = Set(downloads.compactMap { $0.file.flatMap(url(for:))?.lastPathComponent })
    await Self.removeFiles(files.filter { !referenced.contains($0.lastPathComponent) })
  }

  /// Removes listed copies of streams no longer being made into downloads.
  private func removePartials(among directories: [URL]) async {
    guard let downloads = inventory() else { return }
    let used = Set(downloads.lazy.filter { $0.status == .transferring }.map(\.id.uuidString))
    await Self.removeFiles(directories.filter { !used.contains($0.lastPathComponent) })
  }

  // MARK: Transfer events

  fileprivate func stageMedia(_ task: URLSessionDownloadTask, temporaryURL: URL) {
    guard let id = transferID(task), let download = transferringDownload(id: id) else { return }
    if let streamed = StreamFile(in: partial(of: id)) {
      if stageRest(of: streamed, task, temporaryURL: temporaryURL, for: download) { return }
      // A publisher with other media now may have given all of it. Otherwise it's asked to.
      try? FileManager.default.removeItem(at: streamed.directory)
      guard (task.response as? HTTPURLResponse)?.statusCode == 200 else {
        mismatched.insert(id)
        return
      }
    }
    // A transfer resumed from where it stopped asks for the rest of the file, so its
    // response is Partial Content, though the file it hands over is whole.
    guard let response = task.response as? HTTPURLResponse,
      (200..<300).contains(response.statusCode),
      response.url.map(PodcastURL.isPublicHTTPS) == true
    else {
      fail(download, String(localized: "The publisher could not provide the audio file."))
      return
    }
    guard !response.isText else {
      fail(download, String(localized: "The publisher did not return a downloadable media file."))
      return
    }
    let ext = response.mediaFileExtension(
      listedType: download.episode?.audioMediaType, source: download.sourceURL)
    let filename = "\(id.uuidString).\(ext)"
    let destination = mediaDirectory.appending(path: filename)
    do {
      // URLSession deletes the temporary file when this callback returns.
      let size = try temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      guard size > 0 else { throw DownloadError.emptyFile }
      try mediaDirectory.createDirectoryExcludedFromBackup()
      try FileManager.default.moveItem(at: temporaryURL, to: destination)
      download.file = .media(filename)
      try save()
    } catch {
      try? FileManager.default.removeItem(at: destination)
      download.file = nil
      fail(
        download, String(localized: "The audio file could not be saved. Check available storage."))
    }
  }

  /// Stages what was missing from a copy of a stream, unless the response is something else. It's
  /// put together before it's checked.
  private func stageRest(
    of streamed: StreamFile, _ task: URLSessionDownloadTask, temporaryURL: URL,
    for download: Download
  ) -> Bool {
    let size = try? temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
    guard let response = task.response as? HTTPURLResponse, let size,
      streamed.isMissingPart(response, size: size),
      (try? FileManager.default.moveItem(
        at: temporaryURL, to: Self.rest(in: streamed.directory))) != nil
    else { return false }
    download.file = .media("\(download.id.uuidString).\(streamed.record.fileExtension)")
    try? save()
    return true
  }

  fileprivate func stageStream(_ task: AVAssetDownloadTask, location: URL) {
    guard let id = transferID(task), let path = Self.homeRelativePath(location),
      let download = transferringDownload(id: id)
    else { return }
    download.file = .stream(path)
    do {
      try save()
    } catch {
      fail(download, String(localized: "The stream location could not be saved."))
      task.cancel()
    }
  }

  fileprivate func completed(_ task: URLSessionTask, sessionID: String?, error: Error?) {
    guard let id = transferID(task) else { return }
    tasks.removeValue(forKey: id)
    guard let download = transferringDownload(id: id) else { return }
    if let error {
      if restart(download, after: error) { return }
      let message =
        (error as? URLError)?.code == .cancelled
        ? String(localized: "The download was interrupted. Try again.")
        : String(
          localized: "The download could not finish. Check your connection and available storage.")
      fail(download, message)
    } else if mismatched.remove(id) != nil, let episode = download.episode {
      transfer(episode, for: download)
    } else if validate(download, sessionID: sessionID) == nil {
      fail(
        download,
        String(localized: "The publisher media could not be saved for offline playback."))
    }
  }

  /// Picks up a transfer the system stopped because the app was force quit or can't run in
  /// the background: from where it got to when the system kept its data, otherwise from the
  /// start.
  private func restart(_ download: Download, after error: Error) -> Bool {
    guard let error = error as? URLError, error.code == .cancelled,
      let reason = error.backgroundTaskCancelledReason,
      reason == .userForceQuitApplication || reason == .backgroundUpdatesDisabled,
      let episode = download.episode
    else { return false }
    // What's missing from a copy of a stream is asked for again: where it got to counts from
    // the start of that, not of the media.
    let streamed = StreamFile(in: partial(of: download.id))
    let resumed =
      streamed == nil
      ? error.downloadTaskResumeData.map(mediaSession.downloadTask(withResumeData:)) : nil
    let task =
      resumed ?? makeTask(for: episode, automatic: download.isAutomatic, continuing: streamed)
    // A stream starts over in a new package.
    if case .stream = download.file, let partial = download.file.flatMap(url(for:)) {
      download.file = nil
      try? save()
      Task(priority: .utility) { await Self.removeFiles([partial]) }
    }
    task.taskDescription = download.id.uuidString
    tasks[download.id] = task
    task.resume()
    return true
  }

  fileprivate func finishedEvents(_ session: URLSession) {
    guard let identifier = session.configuration.identifier else { return }
    finishedSessions.insert(identifier)
    finishBackgroundEvents(for: identifier)
  }

  private func finishBackgroundEvents(for sessionID: String) {
    guard finishedSessions.contains(sessionID),
      !validations.values.contains(where: { $0.session == sessionID })
    else { return }
    finishedSessions.remove(sessionID)
    completions.removeValue(forKey: sessionID)?()
  }

  /// Checks that a finished file can be played before offering it offline.
  @discardableResult
  private func validate(_ download: Download, sessionID: String? = nil) -> Task<Void, Never>? {
    guard let file = download.file, let url = url(for: file) else { return nil }
    let id = download.id
    if let running = validations[id] {
      if running.session == nil, let sessionID { validations[id] = (running.task, sessionID) }
      return running.task
    }
    let partial = partial(of: id)
    let task = Task { [weak self] in
      let streamed = await Self.assemble(partial, at: url)
      let ready = await Self.isPlayable(file, at: url)
      guard !Task.isCancelled, let self else { return }
      self.finishValidation(id: id, file: file, ready: ready, streamed: streamed)
    }
    validations[id] = (task, sessionID)
    return task
  }

  private func finishValidation(id: UUID, file: DownloadFile, ready: Bool, streamed: Bool) {
    guard let running = validations.removeValue(forKey: id) else { return }
    defer { if let session = running.session { finishBackgroundEvents(for: session) } }
    guard let download = download(id: id), download.file == file,
      download.status == .transferring
    else { return }
    if ready {
      download.status = .available
      download.failureReason = nil
      if download.isAutomatic { onAutomaticSlotReleased?() }
      try? save()
    } else if streamed, let episode = download.episode {
      // What streamed didn't make a whole file, so all of it downloads.
      if let unreadable = url(for: file) { try? FileManager.default.removeItem(at: unreadable) }
      download.file = nil
      try? save()
      transfer(episode, for: download)
    } else {
      fail(download, String(localized: "This download is unreadable. Download it again."))
    }
  }

  private func cancelValidation(for id: UUID) {
    guard let running = validations.removeValue(forKey: id) else { return }
    running.task.cancel()
    if let session = running.session { finishBackgroundEvents(for: session) }
  }

  private func fail(_ download: Download, _ reason: String) {
    let releasesSlot = download.isAutomatic && download.status == .transferring
    download.status = .failed
    download.failureReason = reason
    try? save()
    if releasesSlot { onAutomaticSlotReleased?() }
  }

  // MARK: Storage

  /// Every download record, or nil when they can't be read.
  private func inventory() -> [Download]? {
    do {
      return try context.fetch(FetchDescriptor<Download>())
    } catch {
      Self.log.error("Could not read downloads: \(error.localizedDescription)")
      return nil
    }
  }

  private func download(id: UUID) -> Download? {
    context.first(Download.withID(id))
  }

  /// The record a transfer event belongs to while the transfer is wanted. An event for one
  /// presumed interrupted puts it back in progress.
  private func transferringDownload(id: UUID) -> Download? {
    guard let download = download(id: id) else { return nil }
    if download.status == .failed, presumedInterrupted.remove(id) != nil {
      download.status = .transferring
      download.failureReason = nil
    }
    return download.status == .transferring ? download : nil
  }

  /// Makes and saves a change you asked for, as `ModelContext.commit` does.
  private func commit(_ changes: () -> Void) throws {
    do {
      try context.commit(changes)
    } catch {
      Self.log.error("Could not save downloads: \(error.localizedDescription)")
      throw DownloadError.couldNotSave
    }
  }

  /// Saves what a transfer did. A save that fails keeps the changes for a later save.
  private func save() throws {
    do {
      try context.save()
    } catch {
      Self.log.error("Could not save downloads: \(error.localizedDescription)")
      throw DownloadError.couldNotSave
    }
  }

  private func transferID(_ task: URLSessionTask) -> UUID? {
    task.taskDescription.flatMap(UUID.init(uuidString:))
  }

  private func url(for file: DownloadFile) -> URL? {
    switch file {
    case .media(let filename):
      guard !filename.contains("/"), !filename.hasPrefix(".") else { return nil }
      return mediaDirectory.appending(path: filename)
    case .stream(let path):
      let url = URL(fileURLWithPath: NSHomeDirectory()).appending(path: path).standardizedFileURL
      return Self.homeRelativePath(url) == path ? url : nil
    }
  }

  private static func homeRelativePath(_ url: URL) -> String? {
    let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path + "/"
    let path = url.standardizedFileURL.path
    guard url.isFileURL, path.hasPrefix(home), url.pathExtension.lowercased() == "movpkg" else {
      return nil
    }
    return String(path.dropFirst(home.count))
  }

  private static func configuration(_ identifier: String) -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
    configuration.sessionSendsLaunchEvents = true
    configuration.httpShouldSetCookies = false
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    return configuration
  }

  /// Where what's missing from a copy of a stream is put once it's downloaded.
  private nonisolated static func rest(in partial: URL) -> URL { partial.appending(path: "rest") }

  /// Puts the copy of a stream and what was missing from it together, and returns whether there
  /// was a copy.
  @concurrent
  private nonisolated static func assemble(_ partial: URL, at url: URL) async -> Bool {
    guard FileManager.default.fileExists(atPath: partial.path) else { return false }
    do {
      guard let streamed = StreamFile(in: partial) else { throw CocoaError(.fileNoSuchFile) }
      if streamed.missing != nil { try streamed.fill(from: rest(in: partial)) }
      streamed.close()
      try url.deletingLastPathComponent().createDirectoryExcludedFromBackup()
      try FileManager.default.moveItem(at: streamed.mediaURL, to: url)
    } catch {
      log.error("Could not finish a streamed download: \(error.localizedDescription)")
    }
    try? FileManager.default.removeItem(at: partial)
    return true
  }

  @concurrent
  private nonisolated static func isPlayable(_ file: DownloadFile, at url: URL) async -> Bool {
    let asset = AVURLAsset(url: url)
    switch file {
    case .media: return (try? await asset.load(.isPlayable)) == true
    case .stream: return asset.assetCache?.isPlayableOffline == true
    }
  }

  @concurrent
  private nonisolated static func missingFiles(_ locations: [(UUID, URL?)]) async -> Set<UUID> {
    Set(
      locations.compactMap { id, url in
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return id }
        return nil
      })
  }

  @concurrent
  private nonisolated static func files(in directory: URL) async -> [URL] {
    (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))
      ?? []
  }

  @concurrent
  private nonisolated static func removeFiles(_ urls: [URL]) async {
    for url in urls { try? FileManager.default.removeItem(at: url) }
  }
}

/// What automatic downloads wait for on the network there is.
enum NetworkWait {
  case wiFi, lowDataMode

  var title: LocalizedStringResource {
    switch self {
    case .wiFi: "Waiting for Wi-Fi"
    case .lowDataMode: "Waiting for Low Data Mode to End"
    }
  }
}

/// Follows whether the network is one automatic downloads use.
@MainActor
@Observable
private final class AutomaticDownloadNetwork {
  private(set) var wait: NetworkWait?
  @ObservationIgnored private let monitor = NWPathMonitor()

  init() {
    monitor.pathUpdateHandler = { [weak self] path in
      MainActor.assumeIsolated { self?.update(path) }
    }
    monitor.start(queue: .main)
  }

  isolated deinit {
    monitor.cancel()
  }

  private func update(_ path: NWPath) {
    let wait: NetworkWait? =
      if path.status != .satisfied {
        nil
      } else if path.isExpensive {
        .wiFi
      } else {
        path.isConstrained ? .lowDataMode : nil
      }
    if self.wait != wait { self.wait = wait }
  }
}

enum DownloadError: LocalizedError {
  case couldNotSave
  case insecureSource
  case emptyFile
  case inUse
  case libraryUnavailable

  var errorDescription: String? {
    switch self {
    case .couldNotSave: String(localized: "The download library could not be updated.")
    case .insecureSource: String(localized: "This episode does not have a secure download URL.")
    case .emptyFile: String(localized: "The publisher returned an empty file.")
    case .inUse: String(localized: "Pause this episode before removing its download.")
    case .libraryUnavailable:
      String(localized: "Downloads are unavailable until Podvelin can open your library.")
    }
  }
}

@MainActor
private final class TransferDelegate: NSObject, URLSessionDownloadDelegate, AVAssetDownloadDelegate
{
  private weak var manager: DownloadManager?

  init(manager: DownloadManager) {
    self.manager = manager
  }

  // Both sessions deliver callbacks on the main queue. Handling them synchronously lets
  // the manager move a finished file before URLSession removes it.
  nonisolated func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    MainActor.assumeIsolated { manager?.stageMedia(downloadTask, temporaryURL: location) }
  }

  nonisolated func urlSession(
    _ session: URLSession, assetDownloadTask: AVAssetDownloadTask, willDownloadTo location: URL
  ) {
    MainActor.assumeIsolated { manager?.stageStream(assetDownloadTask, location: location) }
  }

  nonisolated func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
  ) {
    MainActor.assumeIsolated {
      manager?.completed(task, sessionID: session.configuration.identifier, error: error)
    }
  }

  nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    MainActor.assumeIsolated { manager?.finishedEvents(session) }
  }
}
