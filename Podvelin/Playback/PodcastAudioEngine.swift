import AVFoundation
import Foundation

@MainActor
final class PodcastAudioEngine {
  enum Event: Sendable {
    case clock
    case transport
    case finished
    case failed
    case outputChanged
  }

  enum Source: Sendable {
    /// A file, or a stream that isn't kept.
    case media(URL)
    /// A stream that's kept as it plays. One that `waits` loads once there's a connection,
    /// rather than failing without one.
    case keptStream(URL, listedType: String?, waits: Bool)
  }

  private struct MediaError: Error {}
  private struct SessionActivationError: Error {}

  private struct SessionTransition {
    let id: UUID
    let revision: UUID
    let activates: Bool
    let task: Task<Void, Error>
  }

  /// How long the media may take to move or to go on before it counts as stalled.
  private static let stallDelay = Duration.milliseconds(500)
  private static let sessionConfigurationQueue = DispatchQueue(
    label: AppIdentifier.scoped("audio-session"), qos: .userInitiated)

  private(set) var player = AVPlayer()
  private(set) var gainTap: PlaybackGainTap?
  private(set) var usesAirPlay = false
  private let streams: StreamCache
  private var stream: StreamCache.Stream?
  private var streamFailed = false
  /// What the open stream ran into, though it may load yet.
  private var openTrouble: StreamCache.Trouble?
  /// Whether a stream that can't be reached is opened again until it can.
  private var awaitsConnection = false
  /// The last stream closing, with what may play it if it failed.
  private var streamClosing: Task<StreamCache.Recovery, Never>?
  private var loadingAsset: AVURLAsset?
  private var readiness: (id: ObjectIdentifier, continuation: CheckedContinuation<Void, Error>)?
  private var timeObserver: Any?
  private var transportObservation: NSKeyValueObservation?
  private var outputObservation: NSKeyValueObservation?
  private var itemObservation: NSKeyValueObservation?
  private var clockObservation: NSObjectProtocol?
  private var clockCheck: Task<Void, Never>?
  /// The move under way.
  private var seekID: UUID?
  /// Where the media stalled, until it plays on from there.
  private var stall: Double?
  private var notifications: [NSObjectProtocol] = []
  private var sessionConfigured = false
  private var sessionActive = false
  private var sessionRevision = UUID()
  private var sessionTransition: SessionTransition?
  var onEvent: ((Event) -> Void)?

  init(streams: StreamCache) {
    self.streams = streams
    connectPlayer()
  }

  isolated deinit {
    disconnectPlayer()
  }

  var position: Double? {
    let seconds = player.currentTime().seconds
    return seconds.isFinite ? max(0, seconds) : nil
  }

  var duration: Double? {
    guard let seconds = player.currentItem?.duration.seconds, seconds.isFinite, seconds > 0 else {
      return nil
    }
    return seconds
  }

  /// The player also says it plays when there's nothing loaded to play, as after a move without
  /// a connection, so it counts as playing only while the media doesn't stall.
  var isPlaying: Bool { player.timeControlStatus == .playing && stall == nil }

  var asset: AVURLAsset? { player.currentItem?.asset as? AVURLAsset }

  /// Whether what plays goes through the stream cache, so loading it again after a failure
  /// may play it otherwise.
  var playsKeptStream: Bool { stream.map { $0.media != .unkept } ?? false }

  /// Why the stream doesn't load now, though it may yet.
  var streamTrouble: StreamCache.Trouble? { awaitsConnection ? .connection : openTrouble }

  var isSessionReady: Bool { sessionActive && sessionTransition == nil }

  func refreshOutputRoute() {
    usesAirPlay =
      player.isExternalPlaybackActive
      || AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
  }

  func load(_ source: Source, gain: Double) async throws {
    switch source {
    case .media(let url):
      try await load(AVURLAsset(url: url), gain: gain)
    case .keptStream(let url, let listedType, let waits):
      try await loadKeptStream(url, listedType: listedType, waits: waits, gain: gain)
    }
  }

  /// Loads a stream through the cache, again for as long as the cache has another way to, or
  /// until it can be reached when it waits for that.
  private func loadKeptStream(
    _ url: URL, listedType: String?, waits: Bool, gain: Double
  ) async throws {
    var failures = 0
    defer { awaitsConnection = false }
    while true {
      _ = await streamClosing?.value
      let opened = await streams.open(
        url, listedType: listedType,
        onFailure: { [weak self] id in
          Task { @MainActor [weak self] in self?.handleStreamFailure(id) }
        },
        onTrouble: { [weak self] id, trouble in
          Task { @MainActor [weak self] in self?.handleStreamTrouble(id, trouble) }
        })
      guard !Task.isCancelled else {
        await streams.close(opened)
        throw CancellationError()
      }
      stream = opened
      streamFailed = false
      do {
        try await load(opened.asset, gain: gain)
        if streamFailed { throw MediaError() }
        return
      } catch {
        try Task.checkCancellation()
        streamFailed = true
        unload()
        switch await streamClosing?.value {
        case .reopen: continue
        case .wait where waits:
          failures += 1
          try await waitForConnection(.seconds(min(failures, StreamCache.longestRetryDelay)))
        default: throw error
        }
      }
    }
  }

  /// Waits before a stream that can't be reached is opened again. The player is asked to play
  /// meanwhile, with nothing to play: paused, the system would suspend the app in the background,
  /// and it wouldn't notice the connection.
  private func waitForConnection(_ delay: Duration) async throws {
    try Task.checkCancellation()
    awaitsConnection = true
    player.play()
    onEvent?(.transport)
    try await Task.sleep(for: delay)
  }

  private func load(_ asset: AVURLAsset, gain: Double) async throws {
    try Task.checkCancellation()
    loadingAsset = asset
    defer {
      if loadingAsset === asset { loadingAsset = nil }
    }
    let pathExtension = asset.url.pathExtension.lowercased()
    let track: AVAssetTrack?
    if pathExtension == "m3u8" || pathExtension == "movpkg" {
      track = nil
    } else {
      track = try? await asset.loadTracks(withMediaType: .audio).first
    }
    try Task.checkCancellation()

    let item = AVPlayerItem(asset: asset)
    item.audioTimePitchAlgorithm = .spectral
    let tap = PlaybackGainTap()
    tap.setDecibels(usesAirPlay ? 0 : gain)
    // A source that cannot install a tap still has clean transport.
    if let mix = try? tap.audioMix(track: track) {
      item.audioMix = mix
      gainTap = tap
    }
    observeStatus(of: item)
    // The item plays only once it's asked to, after a wait for a connection too.
    player.pause()
    player.replaceCurrentItem(with: item)
    try await waitUntilReady(item)
    try Task.checkCancellation()
  }

  func prepareSessionInParallel() {
    _ = changeSessionActivation(to: true)
  }

  func prepareToPlay() async throws {
    try Task.checkCancellation()
    try await changeSessionActivation(to: true)?.value
    try Task.checkCancellation()
    guard sessionActive else { throw SessionActivationError() }
  }

  func play(rate: Double) {
    let rate = Float(rate)
    player.defaultRate = rate
    if let url = asset?.url, url.isFileURL, url.pathExtension.lowercased() != "movpkg", !usesAirPlay
    {
      player.playImmediately(atRate: rate)
    } else {
      player.play()
    }
  }

  func setRate(_ rate: Double) {
    player.defaultRate = Float(rate)
    if player.rate != 0 { player.rate = Float(rate) }
  }

  func pause() {
    player.pause()
  }

  func noteSessionDeactivation() {
    sessionActive = false
    sessionRevision = UUID()
  }

  func releaseSession() {
    _ = changeSessionActivation(to: false)
  }

  /// Moves the media. While it can't play from there, the player goes on with what it played
  /// before, which is silenced. It isn't paused: the system would suspend the app in the
  /// background, and it couldn't play once that loads.
  func seek(to position: Double) async -> Bool {
    guard !Task.isCancelled, let item = player.currentItem else { return false }
    let id = UUID()
    seekID = id
    let delay = Task { [weak self] in
      try? await Task.sleep(for: Self.stallDelay)
      guard !Task.isCancelled, let self, self.seekID == id else { return }
      self.player.volume = 0
      self.stall(at: position)
    }
    let finished = await withCheckedContinuation { continuation in
      item.seek(
        to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero,
        toleranceAfter: .zero
      ) { finished in continuation.resume(returning: finished) }
    }
    delay.cancel()
    if seekID == id {
      seekID = nil
      player.volume = 1
      // A stall this move didn't run into was elsewhere.
      if stall != position { stall = nil }
      checkClock()
    }
    return finished
  }

  func unload() {
    pause()
    if let readiness { finishReadiness(.failure(CancellationError()), for: readiness.id) }
    loadingAsset?.cancelLoading()
    loadingAsset = nil
    player.currentItem?.cancelPendingSeeks()
    forgetStall()
    itemObservation = nil
    player.replaceCurrentItem(with: nil)
    gainTap = nil
    closeStream()
  }

  private func closeStream() {
    guard let stream else { return }
    let failed = streamFailed
    self.stream = nil
    streamFailed = false
    openTrouble = nil
    streamClosing = Task { [streams] in
      if failed { return await streams.closeFailed(stream) }
      await streams.close(stream)
      return .fail
    }
  }

  func rebuildPlayer() {
    unload()
    disconnectPlayer()
    player = AVPlayer()
    sessionConfigured = false
    noteSessionDeactivation()
    connectPlayer()
  }

  private func changeSessionActivation(to active: Bool) -> Task<Void, Error>? {
    let revision = sessionRevision
    if let pending = sessionTransition, pending.revision == revision, pending.activates == active {
      return pending.task
    }
    guard sessionTransition != nil || sessionActive != active else { return nil }

    let id = UUID()
    let previous = sessionTransition?.task
    // The system can finish a session change after its playback request was cancelled.
    // A new change waits for that result before making another request.
    let task = Task {
      defer {
        if sessionTransition?.id == id { sessionTransition = nil }
      }
      _ = try? await previous?.value
      guard sessionRevision == revision else { throw SessionActivationError() }
      guard sessionActive != active else { return }

      let session = AVAudioSession.sharedInstance()
      if active {
        if !sessionConfigured {
          try await Self.configureSessionCategory()
          guard sessionRevision == revision else { throw SessionActivationError() }
          sessionConfigured = true
        }
        guard try await session.activate(), sessionRevision == revision else {
          throw SessionActivationError()
        }
        sessionActive = true
        refreshOutputRoute()
      } else {
        _ = try? await session.deactivate(options: .notifyOthersOnDeactivation)
        if sessionRevision == revision { sessionActive = false }
      }
    }
    sessionTransition = SessionTransition(id: id, revision: revision, activates: active, task: task)
    return task
  }

  private static func configureSessionCategory() async throws {
    // Setting the category can block while the media server configures the route.
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      sessionConfigurationQueue.async {
        continuation.resume(
          with: Result {
            try AVAudioSession.sharedInstance().setCategory(
              .playback, mode: .spokenAudio, policy: .longFormAudio)
          })
      }
    }
  }

  private func connectPlayer() {
    player.automaticallyWaitsToMinimizeStalling = true
    refreshOutputRoute()
    timeObserver = player.addPeriodicTimeObserver(
      forInterval: CMTime(value: 1, timescale: 4), queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.endStall()
        self?.onEvent?(.clock)
      }
    }
    transportObservation = player.observe(\.timeControlStatus, options: [.new]) {
      @Sendable [weak self] _, _ in
      Task { @MainActor [weak self] in
        self?.checkClock()
        self?.onEvent?(.transport)
      }
    }
    outputObservation = player.observe(\.isExternalPlaybackActive, options: [.new]) {
      @Sendable [weak self] _, _ in
      Task { @MainActor [weak self] in
        self?.refreshOutputRoute()
        self?.onEvent?(.outputChanged)
      }
    }
    let events: [(Notification.Name, Event)] = [
      (AVPlayerItem.didPlayToEndTimeNotification, .finished),
      (AVPlayerItem.failedToPlayToEndTimeNotification, .failed),
    ]
    notifications = events.map { name, event in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
        [weak self] note in
        guard let item = note.object as? AVPlayerItem else { return }
        let id = ObjectIdentifier(item)
        MainActor.assumeIsolated {
          guard let self, let current = self.player.currentItem, ObjectIdentifier(current) == id
          else { return }
          if event == .failed { self.handleFailure() } else { self.onEvent?(event) }
        }
      }
    }
  }

  private func observeStatus(of item: AVPlayerItem) {
    itemObservation = item.observe(\.status, options: [.new]) {
      @Sendable [weak self, weak item] _, _ in
      Task { @MainActor [weak self, weak item] in
        guard let self, let item, item === self.player.currentItem else { return }
        self.handleItemStatus(item)
      }
    }
  }

  private func waitUntilReady(_ item: AVPlayerItem) async throws {
    let id = ObjectIdentifier(item)
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        guard !Task.isCancelled else {
          continuation.resume(throwing: CancellationError())
          return
        }
        readiness = (id, continuation)
        handleItemStatus(item)
      }
    } onCancel: { [weak self] in
      Task { @MainActor [weak self] in
        self?.finishReadiness(.failure(CancellationError()), for: id)
      }
    }
  }

  private func handleItemStatus(_ item: AVPlayerItem) {
    let id = ObjectIdentifier(item)
    switch item.status {
    case .readyToPlay:
      observeClock(of: item)
      finishReadiness(.success(()), for: id)
    case .failed:
      if !finishReadiness(.failure(item.error ?? MediaError()), for: id) { handleFailure() }
    default:
      break
    }
  }

  private func observeClock(of item: AVPlayerItem) {
    if let clockObservation { NotificationCenter.default.removeObserver(clockObservation) }
    // The player posts this from a thread of its own, which mustn't wait for the main thread:
    // that may be waiting for the player.
    clockObservation = item.timebase.map { timebase in
      NotificationCenter.default.addObserver(
        forName: CMTimebase.effectiveRateChanged, object: timebase, queue: nil
      ) { @Sendable [weak self] _ in
        Task { @MainActor [weak self] in self?.checkClock() }
      }
    }
  }

  /// Notes a stall if the player says it plays but the media's clock stays stopped.
  private func checkClock() {
    clockCheck?.cancel()
    clockCheck = nil
    guard stall == nil, isPlaying, clockIsStopped else { return }
    clockCheck = Task { [weak self] in
      try? await Task.sleep(for: Self.stallDelay)
      guard !Task.isCancelled, let self else { return }
      self.clockCheck = nil
      guard self.isPlaying, self.clockIsStopped, let position = self.position else { return }
      self.stall(at: position)
    }
  }

  private var clockIsStopped: Bool { player.currentItem?.timebase?.rate == 0 }

  private func stall(at position: Double) {
    guard stall != position else { return }
    stall = position
    onEvent?(.transport)
  }

  /// Ends a stall once the media plays on. Its clock also starts for a moment now and then while
  /// there's still nothing to play.
  private func endStall() {
    guard let stall, seekID == nil, let position, abs(position - stall) > 0.2 else { return }
    self.stall = nil
    onEvent?(.transport)
  }

  private func forgetStall() {
    if let clockObservation { NotificationCenter.default.removeObserver(clockObservation) }
    clockObservation = nil
    clockCheck?.cancel()
    clockCheck = nil
    seekID = nil
    stall = nil
    player.volume = 1
  }

  private func handleStreamFailure(_ id: UUID) {
    guard stream?.id == id else { return }
    if let readiness {
      finishReadiness(.failure(MediaError()), for: readiness.id)
    } else {
      handleFailure()
    }
  }

  private func handleStreamTrouble(_ id: UUID, _ trouble: StreamCache.Trouble?) {
    guard stream?.id == id else { return }
    openTrouble = trouble
    onEvent?(.transport)
  }

  private func handleFailure() {
    streamFailed = stream != nil
    onEvent?(.failed)
  }

  @discardableResult
  private func finishReadiness(_ result: Result<Void, Error>, for id: ObjectIdentifier) -> Bool {
    guard let readiness, readiness.id == id else { return false }
    self.readiness = nil
    readiness.continuation.resume(with: result)
    return true
  }

  private func disconnectPlayer() {
    forgetStall()
    if let timeObserver { player.removeTimeObserver(timeObserver) }
    timeObserver = nil
    transportObservation = nil
    outputObservation = nil
    itemObservation = nil
    for observer in notifications { NotificationCenter.default.removeObserver(observer) }
    notifications.removeAll()
  }
}
