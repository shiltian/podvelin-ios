import AVFoundation
import Foundation
import OSLog
import Observation

/// Loads, plays, and seeks the current episode. `PlaybackQueue` decides which episode is
/// current; this type owns the player, the transport state, and the media clock.
@MainActor
@Observable
final class PlaybackController {
  enum ControlState: Equatable, Sendable {
    case play
    case pause
    case waiting
    case retry
  }

  private enum MediaPhase {
    case unloaded
    case loading
    case seeking
    case ready
  }

  static let rates = PlaybackSystemControls.rates
  static let gainRange = PlaybackGainTap.range
  static let rewindInterval = PlaybackSystemControls.rewindInterval
  static let forwardInterval = PlaybackSystemControls.forwardInterval
  private static let checkpointInterval: Duration = .seconds(5)
  private static let log = Logger(category: "Playback")

  let queue: PlaybackQueue
  @ObservationIgnored private(set) lazy var sleepTimer = SleepTimer { [weak self] in self?.pause() }

  private(set) var currentEpisode: Episode?
  private(set) var currentEntryID: String?
  private(set) var context: PlaybackContextID?
  private(set) var rate = 1.0
  private(set) var gain = 0.0
  private(set) var duration = 0.0
  private(set) var isPlaying = false
  private(set) var isPlaybackRequested = false
  private(set) var isBuffering = false
  private(set) var errorMessage: String?
  private(set) var persistenceError: String?
  private(set) var gainLimitation: String?
  private(set) var activeLocalURL: URL?
  /// The media the player loaded. A feed refresh or a finished download can change the
  /// episode's media without changing what plays.
  private(set) var loadedEdition: TranscriptMediaEdition?
  private(set) var videoPlayer: AVPlayer
  private var confirmedPosition = 0.0
  private var requestedPosition: Double?
  /// The media a queued transcript seek was timed against. The seek is dropped if other
  /// media loads, as when an unreadable download falls back to the stream.
  @ObservationIgnored private var requestedEdition: TranscriptMediaEdition?

  @ObservationIgnored private let engine: PodcastAudioEngine
  @ObservationIgnored private let system = PlaybackSystemControls()
  @ObservationIgnored private let preferences: AppPreferences
  @ObservationIgnored private let localFile: (Episode) -> URL?
  @ObservationIgnored private let invalidateDownload: (Episode, URL) -> Void
  @ObservationIgnored private var phase = MediaPhase.unloaded
  @ObservationIgnored private var resumeAfterInterruption = false
  @ObservationIgnored private var operation: Task<Void, Never>?
  @ObservationIgnored private var deadline: Task<Void, Never>?
  @ObservationIgnored private var bufferingDelay: Task<Void, Never>?
  @ObservationIgnored private var episodeDetails: Task<Void, Never>?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var lastCheckpoint = ContinuousClock.now
  @ObservationIgnored private var gainProbe = GainProbe()

  init(
    queue: PlaybackQueue, preferences: AppPreferences,
    localFile: @escaping (Episode) -> URL? = { _ in nil },
    invalidateDownload: @escaping (Episode, URL) -> Void = { _, _ in }
  ) {
    let engine = PodcastAudioEngine()
    self.engine = engine
    self.queue = queue
    self.preferences = preferences
    self.localFile = localFile
    self.invalidateDownload = invalidateDownload
    videoPlayer = engine.player
    engine.onEvent = { [weak self] event in self?.handleEngineEvent(event) }
    system.onEvent = { [weak self] event in self?.handleSystemEvent(event) }
    showSelection()
    followEpisodeDetails()
  }

  isolated deinit {
    operation?.cancel()
    deadline?.cancel()
    bufferingDelay?.cancel()
    episodeDetails?.cancel()
  }

  var defaultRate: Double { preferences.values.playbackRate }
  var defaultGain: Double { preferences.values.playbackGain }
  var position: Double { requestedPosition ?? confirmedPosition }
  var controlState: ControlState {
    if errorMessage != nil, phase == .unloaded { return .retry }
    if isBuffering { return .waiting }
    return isPlaybackRequested ? .pause : .play
  }
  var isGainAvailable: Bool { currentEpisode != nil && gainLimitation == nil }
  var hasShowGainOverride: Bool { currentEpisode?.show?.gain != nil }

  /// Whether an episode is the one loaded in the player, for rows that stand for the
  /// episode. Its state is the same wherever it appears. An occurrence only narrows the
  /// match inside the active context, where a playlist can list the same episode twice.
  func isCurrent(_ episodeID: String, as occurrence: PlaybackOccurrence? = nil) -> Bool {
    guard currentEpisode?.id == episodeID else { return false }
    guard let occurrence, occurrence.context == context else { return true }
    return occurrence.entryID == currentEntryID
  }

  /// Whether a context's saved place is the one loaded in the player, for controls that
  /// resume a show or playlist. The same episode loaded from elsewhere is a different place,
  /// with its own position and upcoming episodes.
  func isCurrent(_ place: PlaybackOccurrence) -> Bool {
    place.context == context && place.entryID == currentEntryID
  }

  /// Whether the episode is loaded with media of an edition, or will load it when played.
  /// A transcript's times only apply to the edition it was made for.
  func isCurrent(_ episodeID: String, playing edition: TranscriptMediaEdition) -> Bool {
    guard isCurrent(episodeID) else { return false }
    return loadedEdition.map { $0.matches(edition) } ?? true
  }

  /// Whether a Continue Playing item is loaded: its context's place, or the episode when no
  /// context holds it.
  func isCurrent(_ continuation: PlaybackContinuation) -> Bool {
    continuation.occurrence.map(isCurrent) ?? isCurrent(continuation.episode.id)
  }

  /// The resume position for a row: the context's own place when it holds this episode,
  /// otherwise the episode's latest progress.
  func savedPosition(for episode: Episode, in context: PlaybackContextID? = nil) -> Double {
    if let context, let state = queue.record(for: context)?.state,
      state.current?.episodeID == episode.id
    {
      return state.position
    }
    return episode.isPlayed ? 0 : episode.progress
  }

  // MARK: Starting playback

  func play(_ episode: Episode, resumingAt savedPosition: Double? = nil) {
    let context = PlaybackContextID.episode(episode.id)
    if savedPosition == nil, queue.record(for: context)?.state.current?.episodeID == episode.id {
      resume(context: context)
      return
    }
    checkpoint()
    queue.start(
      context, entries: [PlaybackEntry(episode: episode)], startingAt: episode.id,
      position: savedPosition ?? 0)
    activateSelection(autoplay: true)
  }

  func play(context: PlaybackContextID, entries: [PlaybackEntry], startingAt id: String) {
    guard let entry = entries.first(where: { $0.id == id }) else { return }
    if let saved = queue.record(for: context)?.state.current, saved == entry.reference {
      resume(context: context, entries: entries)
      return
    }
    checkpoint()
    let position: Double
    if case .show = context { position = savedPosition(for: entry.episode) } else { position = 0 }
    guard
      queue.start(context, entries: entries, startingAt: id, position: position)
    else { return }
    activateSelection(autoplay: true)
  }

  func resume(context: PlaybackContextID, entries: [PlaybackEntry]? = nil) {
    guard queue.record(for: context)?.state.current != nil else { return }
    checkpoint()
    let switching = queue.activeContext != context
    guard queue.resume(context) else { return }
    if let entries { queue.updateContinuation(for: context, entries: entries) }
    if switching {
      activateSelection(autoplay: true)
    } else {
      save()
      beginPlayback()
    }
  }

  func updateContinuation(
    for context: PlaybackContextID, entries: @autoclosure () -> [PlaybackEntry]
  ) {
    if queue.updateContinuation(for: context, entries: entries()) { save() }
  }

  func removeContext(_ context: PlaybackContextID, continueEpisode: Bool = false) {
    guard queue.record(for: context) != nil else { return }
    let isActive = queue.activeContext == context
    if isActive { checkpoint() }
    let shouldPlay = isPlaybackRequested
    queue.removeContext(context)
    guard isActive else {
      save()
      return
    }
    if continueEpisode, let episode = currentEpisode {
      queue.start(
        .episode(episode.id), entries: [PlaybackEntry(episode: episode)], startingAt: episode.id,
        position: confirmedPosition)
    }
    activateSelection(autoplay: shouldPlay && continueEpisode)
  }

  // MARK: Queue

  func playNext(_ episode: Episode) { enqueue(episode, first: true) }
  func addToQueue(_ episode: Episode) { enqueue(episode, first: false) }

  /// Queues the show's next unplayed episode in its playback order.
  func playNext(from show: Show, in order: EpisodeOrder) {
    guard let episode = nextCandidate(in: show, order: order) else { return }
    if let existing = queue.items.first(where: { $0.entry.episode.id == episode.id }) {
      guard existing.id != queue.items.first?.id else { return }
      _ = queue.removeQueueItem(existing.id)
    }
    playNext(episode)
  }

  func nextCandidate(in show: Show, order: EpisodeOrder) -> Episode? {
    show.episodes(in: order, filter: .unplayed, limit: 2).first { $0.id != currentEpisode?.id }
  }

  func moveQueueItems(fromOffsets: IndexSet, toOffset: Int) {
    if queue.moveQueueItems(fromOffsets: fromOffsets, toOffset: toOffset) { save() }
  }

  func removeQueueItem(_ id: String) {
    if queue.removeQueueItem(id) { save() }
  }

  func selectQueueItem(_ id: String) {
    checkpoint()
    if queue.advance(to: id) { activateSelection(autoplay: true) }
  }

  private func enqueue(_ episode: Episode, first: Bool) {
    if queue.enqueue(episode, first: first) {
      save()
    } else {
      // With nothing playing, the queued episode becomes ready to start.
      queue.start(
        .episode(episode.id), entries: [PlaybackEntry(episode: episode)], startingAt: episode.id,
        position: 0)
      activateSelection(autoplay: false)
    }
  }

  // MARK: Transport

  func togglePlayback() {
    if isPlaybackRequested {
      pause()
    } else {
      beginPlayback()
    }
  }

  func retry() {
    beginPlayback()
  }

  func pause() {
    let wasWaiting = isPlaybackRequested && !isPlaying
    resumeAfterInterruption = false
    isPlaybackRequested = false
    if phase == .loading || phase == .seeking || (phase == .ready && wasWaiting) {
      checkpoint()
      stopMedia()
      engine.releaseSession()
    } else {
      engine.pause()
      checkpoint()
    }
    refreshTransport()
  }

  func seek(to seconds: Double) {
    seek(to: seconds, timedTo: nil)
  }

  /// Plays the episode if needed and moves to a time in one edition of its media, as from a
  /// transcript. A time for other media would land in the wrong place, so it's dropped.
  func seek(_ episode: Episode, to time: Double, in edition: TranscriptMediaEdition) {
    if isCurrent(episode.id), !isCurrent(episode.id, playing: edition) { return }
    if currentEpisode?.id != episode.id { play(episode) }
    seek(to: time, timedTo: edition)
  }

  private func seek(to seconds: Double, timedTo edition: TranscriptMediaEdition?) {
    guard seconds.isFinite, currentEpisode != nil else { return }
    let target = clampedPosition(seconds)
    if phase == .ready, let seconds = engine.position {
      confirmedPosition = clampedPosition(seconds)
    }
    switch phase {
    case .unloaded, .loading:
      requestedPosition = target
      requestedEdition = edition
    case .seeking, .ready:
      errorMessage = nil
      seekLoadedItem(to: target)
    }
  }

  func skip(by interval: Double) {
    seek(to: position + interval)
  }

  // MARK: Speed and gain

  /// Changes the speed of the current show when it has its own speed, otherwise the default.
  func setRate(_ rate: Double) {
    let bounded = Self.boundedRate(rate)
    if let show = currentEpisode?.show, show.playbackRate != nil {
      setShowRate(bounded, for: show)
    } else {
      guard bounded != defaultRate else { return }
      preferences.setPlaybackRate(bounded)
      refreshRate()
    }
  }

  func setShowRate(_ value: Double?, for show: Show) {
    let bounded = value.map(Self.boundedRate)
    guard show.playbackRate != bounded else { return }
    show.playbackRate = bounded
    if currentEpisode?.show === show { refreshRate() }
    save()
  }

  /// Adjusts gain for the current episode without saving it.
  func setGain(_ decibels: Double) {
    gain = Self.boundedGain(decibels)
    applyGain()
  }

  func saveGainForCurrentShow() {
    guard let show = currentEpisode?.show else { return }
    setShowGain(gain, for: show)
  }

  func clearGainForCurrentShow() {
    guard let show = currentEpisode?.show else { return }
    setShowGain(nil, for: show)
  }

  func setShowGain(_ value: Double?, for show: Show) {
    let bounded = value.map(Self.boundedGain)
    guard show.gain != bounded else { return }
    show.gain = bounded
    if currentEpisode?.show === show { setGain(bounded ?? defaultGain) }
    save()
  }

  /// Applies changed app defaults to the current episode unless its show overrides them.
  func applyAudioPreferences(from previous: AppPreferences.Values) {
    if previous.playbackRate != defaultRate { refreshRate() }
    if previous.playbackGain != defaultGain, !hasShowGainOverride { setGain(defaultGain) }
  }

  private func refreshRate() {
    let effective = currentEpisode?.show?.playbackRate ?? defaultRate
    guard rate != effective else { return }
    rate = effective
    engine.setRate(effective)
    publishNowPlaying()
  }

  // MARK: Sleep timer

  func setSleepTimer(after interval: Duration) {
    guard currentEpisode != nil else { return }
    sleepTimer.start(after: interval)
  }

  func sleepAtEpisodeEnd() {
    guard currentEpisode != nil else { return }
    sleepTimer.stopAtEpisodeEnd()
  }

  // MARK: Persistence

  /// Saves the current position to the active context and the episode.
  func checkpoint() {
    if phase == .ready, let seconds = engine.position {
      confirmedPosition = clampedPosition(seconds)
    }
    persistPosition()
  }

  private func persistPosition() {
    guard currentEpisode != nil else { return }
    queue.checkpoint(confirmedPosition, duration: Self.validDuration(duration))
    lastCheckpoint = .now
    save()
  }

  /// The periodic save while playing, which leaves the queue and the episode alone.
  private func persistProgress() {
    guard currentEpisode != nil else { return }
    queue.recordProgress(confirmedPosition, duration: Self.validDuration(duration))
    lastCheckpoint = .now
    save()
  }

  private func save() {
    do {
      try queue.save()
      persistenceError = nil
    } catch {
      Self.log.error("Could not save playback: \(error.localizedDescription)")
      persistenceError = String(localized: "Playback changes couldn’t be saved.")
    }
  }

  // MARK: Selection

  private func showSelection() {
    let entry = queue.current
    currentEpisode = entry?.episode
    currentEntryID = entry?.id
    context = entry == nil ? nil : queue.activeContext
    let saved = queue.active?.state.position ?? 0
    confirmedPosition = saved.isFinite ? min(Self.maximumPosition, max(0, saved)) : 0
    // A publisher's estimated duration may be shorter than the measured media. Keep the
    // saved time until the actual item supplies its duration.
    duration = (currentEpisode?.knownDuration).map { max($0, confirmedPosition) } ?? 0
    gain = currentEpisode?.show?.gain ?? defaultGain
    refreshRate()
    refreshGainAvailability()
  }

  private func activateSelection(autoplay: Bool) {
    if sleepTimer.stopsAtEpisodeEnd { sleepTimer.cancel() }
    stopMedia()
    errorMessage = nil
    resumeAfterInterruption = false
    showSelection()
    save()
    if autoplay, currentEpisode != nil {
      beginPlayback()
    } else if currentEpisode == nil {
      sleepTimer.cancel()
      engine.releaseSession()
    }
  }

  private func beginPlayback() {
    guard let currentEpisode else { return }
    resumeAfterInterruption = false
    errorMessage = nil
    isPlaybackRequested = true
    switch phase {
    case .unloaded:
      startLoading(currentEpisode)
    case .loading, .seeking:
      if phase == .loading, activeLocalURL != nil {
        engine.prepareSessionInParallel()
      }
      refreshTransport()
    case .ready:
      startReadyItem()
    }
  }

  private func startLoading(_ episode: Episode, useDownload: Bool = true) {
    let token = beginOperation()
    phase = .loading
    let downloaded = useDownload ? localFile(episode) : nil
    let streamURL = episode.audioURL
    let streamEdition = TranscriptMediaEdition(audioURL: streamURL, duration: episode.duration)
    activeLocalURL = downloaded
    loadedEdition = downloaded != nil ? episode.mediaEdition : streamEdition
    if downloaded != nil { engine.prepareSessionInParallel() }
    let engine = self.engine
    let initialGain = gain
    system.setEpisode(episode.metadata)
    refreshTransport()
    operation = Task { [weak self] in
      do {
        if let downloaded {
          do {
            try await engine.load(downloaded, gain: initialGain)
          } catch {
            try Task.checkCancellation()
            guard let self, self.generation == token else { return }
            // An unreadable download falls back to the publisher's stream.
            engine.unload()
            engine.releaseSession()
            self.invalidateDownload(episode, downloaded)
            self.activeLocalURL = nil
            self.loadedEdition = streamEdition
            try await engine.load(streamURL, gain: initialGain)
          }
        } else {
          try await engine.load(streamURL, gain: initialGain)
        }
        guard !Task.isCancelled, let self, self.generation == token else { return }
        self.loadedItem()
      } catch {
        guard !Task.isCancelled, let self, self.generation == token else { return }
        self.fail(
          String(localized: "This episode couldn’t be opened. Check your connection and try again.")
        )
      }
    }
  }

  private func loadedItem() {
    completeOperation()
    phase = .ready
    duration = engine.duration ?? duration
    resetGainProbe()
    if let expected = requestedEdition, loadedEdition?.matches(expected) != true {
      requestedPosition = nil
    }
    requestedEdition = nil
    let target = clampedPosition(position)
    if requestedPosition != nil || target > 0 {
      seekLoadedItem(to: target)
    } else {
      confirmedPosition = target
      startReadyItem()
    }
  }

  private func startReadyItem() {
    guard isPlaybackRequested, operation == nil else {
      refreshTransport()
      return
    }
    if engine.isSessionReady {
      engine.play(rate: rate)
      refreshTransport()
      return
    }
    refreshTransport()

    let token = beginOperation()
    let engine = engine
    operation = Task { [weak self] in
      do {
        try await engine.prepareToPlay()
        guard !Task.isCancelled, let self, self.generation == token else { return }
        self.completeOperation()
        guard self.isPlaybackRequested, self.phase == .ready else { return }
        engine.play(rate: self.rate)
        self.refreshTransport()
      } catch {
        guard !Task.isCancelled, let self, self.generation == token else { return }
        self.fail(
          String(localized: "The audio output couldn’t be started. Try playing the episode again."))
      }
    }
  }

  private func seekLoadedItem(to target: Double) {
    let token = beginOperation()
    phase = .seeking
    requestedPosition = target
    let engine = self.engine
    engine.pause()
    refreshTransport()
    operation = Task { [weak self] in
      guard !Task.isCancelled, self?.generation == token else { return }
      let accepted = await engine.seek(to: target)
      guard !Task.isCancelled, let self, self.generation == token else { return }
      self.completeOperation()
      self.phase = .ready
      self.requestedPosition = nil
      if accepted {
        self.confirmedPosition = self.clampedPosition(engine.position ?? target)
        self.persistPosition()
      } else {
        self.errorMessage = String(localized: "Couldn’t move to that position. Try seeking again.")
      }
      self.startReadyItem()
    }
  }

  /// Starts a cancellable media operation. A newer operation or a 30 second timeout
  /// invalidates it, so a late result can't change the current episode.
  private func beginOperation() -> UUID {
    operation?.cancel()
    deadline?.cancel()
    let token = UUID()
    generation = token
    deadline = Task { [weak self] in
      try? await Task.sleep(for: .seconds(30))
      guard !Task.isCancelled, let self, self.generation == token else { return }
      self.fail(
        String(
          localized: "The episode took too long to respond. Check your connection and try again."))
    }
    return token
  }

  private func completeOperation() {
    operation = nil
    deadline?.cancel()
    deadline = nil
  }

  private func stopMedia() {
    generation = UUID()
    operation?.cancel()
    completeOperation()
    isPlaybackRequested = false
    requestedPosition = nil
    requestedEdition = nil
    phase = .unloaded
    engine.unload()
    activeLocalURL = nil
    loadedEdition = nil
    isPlaying = false
    clearBuffering()
    resetGainProbe()
    system.clear()
  }

  private func fail(_ message: String) {
    if phase == .ready { checkpoint() }
    stopMedia()
    engine.releaseSession()
    errorMessage = message
  }

  // MARK: Events

  private func handleEngineEvent(_ event: PodcastAudioEngine.Event) {
    switch event {
    case .clock:
      guard phase == .ready, let seconds = engine.position else { return }
      if let measured = engine.duration, measured != duration { duration = measured }
      confirmedPosition = clampedPosition(seconds)
      refreshGainAvailability()
      if ContinuousClock.now - lastCheckpoint >= Self.checkpointInterval { persistProgress() }
    case .transport:
      refreshTransport()
    case .finished:
      guard phase == .ready || phase == .seeking, let episode = currentEpisode else { return }
      let shouldPlay = isPlaybackRequested && !sleepTimer.stopsAtEpisodeEnd
      if let measured = Self.validDuration(duration) { episode.measuredDuration = measured }
      episode.finish(at: .now)
      _ = queue.advance()
      activateSelection(autoplay: shouldPlay)
    case .failed:
      guard phase == .ready || phase == .seeking else { return }
      if let episode = currentEpisode, let file = activeLocalURL {
        invalidateDownload(episode, file)
        if isPlaybackRequested {
          checkpoint()
          stopMedia()
          isPlaybackRequested = true
          errorMessage = nil
          startLoading(episode, useDownload: false)
          return
        }
      }
      fail(String(localized: "Playback stopped unexpectedly. Check your connection and try again."))
    case .outputChanged:
      resetGainProbe()
    }
  }

  private func handleSystemEvent(_ event: PlaybackSystemControls.Event) {
    switch event {
    case .play: beginPlayback()
    case .pause: pause()
    case .toggle: togglePlayback()
    case .seek(let seconds): seek(to: seconds)
    case .skip(let interval): skip(by: interval)
    case .rate(let rate): setRate(rate)
    case .routeChanged(let removed):
      if removed { pause() }
      engine.refreshOutputRoute()
      resetGainProbe()
    case .sessionDeactivated(let interrupted):
      if interrupted {
        engine.noteSessionDeactivation()
        let shouldResume = isPlaybackRequested || resumeAfterInterruption
        pause()
        resumeAfterInterruption = shouldResume
      }
    case .considerResuming(let recommended):
      let shouldResume = recommended && resumeAfterInterruption
      resumeAfterInterruption = false
      if shouldResume { beginPlayback() }
    case .mediaReset:
      checkpoint()
      resumeAfterInterruption = false
      stopMedia()
      engine.rebuildPlayer()
      videoPlayer = engine.player
    }
  }

  private func refreshTransport() {
    let playing = isPlaybackRequested && phase == .ready && engine.isPlaying
    if playing != isPlaying { isPlaying = playing }
    // Playing an episode again brings it back to listening history.
    if playing, let currentEpisode, currentEpisode.isHiddenFromHistory {
      currentEpisode.isHiddenFromHistory = false
    }
    if isPlaybackRequested && !isPlaying {
      if !isBuffering, bufferingDelay == nil {
        // Brief transitions don't flash a spinner.
        bufferingDelay = Task { [weak self] in
          try? await Task.sleep(for: .milliseconds(250))
          guard !Task.isCancelled, let self else { return }
          self.bufferingDelay = nil
          self.isBuffering = self.isPlaybackRequested && !self.isPlaying
        }
      }
    } else {
      clearBuffering()
    }
    gainProbe.playbackChanged(isPlaying: isPlaying)
    refreshGainAvailability()
    publishNowPlaying()
  }

  private func clearBuffering() {
    bufferingDelay?.cancel()
    bufferingDelay = nil
    if isBuffering { isBuffering = false }
  }

  private func publishNowPlaying() {
    system.update(position: confirmedPosition, duration: duration, rate: rate, playing: isPlaying)
  }

  /// Shows the loaded episode's details as they are now, so the Lock Screen and CarPlay
  /// follow a title or artwork the publisher edits while it plays.
  private func followEpisodeDetails() {
    let details = Observations { [weak self] in self?.currentEpisode?.metadata }
    episodeDetails = Task { [weak self] in
      for await metadata in details {
        guard let self, !Task.isCancelled else { return }
        guard let metadata, self.phase != .unloaded else { continue }
        if self.system.setEpisode(metadata) { self.publishNowPlaying() }
      }
    }
  }

  // MARK: Gain availability

  private func resetGainProbe() {
    gainProbe.reset(bufferCount: engine.gainTap?.bufferCount ?? 0, isPlaying: isPlaying)
    refreshGainAvailability()
    applyGain()
  }

  private func refreshGainAvailability() {
    let limitation: String?
    if engine.usesAirPlay {
      limitation = String(
        localized: "Gain is unavailable on AirPlay. Adjust volume on your output device.")
    } else if phase == .ready || phase == .seeking {
      if let tap = engine.gainTap {
        let processing = gainProbe.isProcessing(bufferCount: tap.bufferCount)
        limitation =
          tap.hasUnsupportedFormat || !processing
          ? String(localized: "Gain is unavailable for this source on the current output.") : nil
      } else {
        limitation = String(localized: "Gain is unavailable for this source.")
      }
    } else {
      limitation = nil
    }
    if gainLimitation != limitation {
      gainLimitation = limitation
      applyGain()
    }
  }

  private func applyGain() {
    engine.gainTap?.setDecibels(gainLimitation == nil ? gain : 0)
  }

  // MARK: Values

  private func clampedPosition(_ seconds: Double) -> Double {
    guard seconds.isFinite else { return 0 }
    let maximum = duration > 0 ? min(duration, Self.maximumPosition) : Self.maximumPosition
    return min(maximum, max(0, seconds))
  }

  private static let maximumPosition = Double(Int64.max / 1024)

  private static func validDuration(_ value: Double?) -> Double? {
    guard let value, value.isFinite, value > 0 else { return nil }
    return value
  }

  static func boundedGain(_ value: Double) -> Double {
    guard value.isFinite else { return 0 }
    return min(gainRange.upperBound, max(gainRange.lowerBound, value))
  }

  static func boundedRate(_ value: Double) -> Double {
    guard value.isFinite else { return 1 }
    return min(3, max(0.5, value))
  }
}

/// Detects a gain tap that stops receiving audio, as happens when a route such as AirPlay
/// renders the media elsewhere.
private struct GainProbe {
  private static let timeout: Duration = .seconds(4)

  private var baseline: UInt = 0
  private var started: ContinuousClock.Instant?
  private var stalled = false

  mutating func reset(bufferCount: UInt, isPlaying: Bool) {
    baseline = bufferCount
    started = isPlaying ? .now : nil
    stalled = false
  }

  mutating func playbackChanged(isPlaying: Bool) {
    if isPlaying {
      if started == nil { started = .now }
    } else {
      started = nil
    }
  }

  mutating func isProcessing(bufferCount: UInt) -> Bool {
    if bufferCount != baseline {
      stalled = false
    } else if let started, ContinuousClock.now - started >= Self.timeout {
      stalled = true
    }
    return !stalled
  }
}
