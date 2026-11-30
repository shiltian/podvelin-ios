import AVFoundation
import Foundation
import Observation

@MainActor
@Observable
final class PlaybackController {
  enum SleepTimer: Equatable, Sendable {
    case scheduled(ContinuousClock.Instant)
    case endOfEpisode
  }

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

  private(set) var currentEpisode: PodcastEpisode?
  private(set) var currentEntryID: String?
  private(set) var context: PlaybackContextID?
  private(set) var queue = [PlaybackQueueItem]()
  private(set) var playedEpisodeIDs = Set<PodcastEpisode.ID>()
  private(set) var rate = 1.0
  private var showRates = [PodcastShow.ID: Double]()
  private var showGains = [PodcastShow.ID: Double]()
  private var progressRevision = 0
  private var historyRevision = 0
  private var confirmedPosition = 0.0
  private var requestedPosition: Double?
  private(set) var duration = 0.0
  private(set) var isPlaying = false
  private(set) var isPlaybackRequested = false
  private(set) var isBuffering = false
  private(set) var errorMessage: String?
  private(set) var persistenceError: String?
  private(set) var gainLimitation: String?
  private(set) var gain = 0.0
  private(set) var sleepTimer: SleepTimer?
  private(set) var activeLocalURL: URL?
  private(set) var videoPlayer: AVPlayer

  @ObservationIgnored private var state = PlaybackState()
  @ObservationIgnored private let archive: PlaybackArchive
  @ObservationIgnored private let engine: PodcastAudioEngine
  @ObservationIgnored private let system = PlaybackSystemControls()
  @ObservationIgnored private let preferences: AppPreferences
  @ObservationIgnored private let localURL: (PodcastEpisode) -> URL?
  @ObservationIgnored private let episodeByID: (String) -> PodcastEpisode?
  @ObservationIgnored private let downloadedEpisode: (String) -> PodcastEpisode?
  @ObservationIgnored private let invalidateDownload: (PodcastEpisode, URL) -> Void
  @ObservationIgnored private var phase = MediaPhase.unloaded
  @ObservationIgnored private var resumeAfterInterruption = false
  @ObservationIgnored private var restoresHistoryOnPlayback = false
  @ObservationIgnored private var operation: Task<Void, Never>?
  @ObservationIgnored private var deadline: Task<Void, Never>?
  @ObservationIgnored private var sleepTask: Task<Void, Never>?
  @ObservationIgnored private var bufferingDelay: Task<Void, Never>?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var canSave = true
  @ObservationIgnored private var restored = false
  @ObservationIgnored private var earlyMetadata = [PodcastEpisode.ID: PodcastEpisode]()
  @ObservationIgnored private var lastCheckpoint = ContinuousClock.now
  @ObservationIgnored private var tapBaseline: UInt = 0
  @ObservationIgnored private var gainProbeStarted: ContinuousClock.Instant?
  @ObservationIgnored private var gainProbeExpired = false

  init(
    directory: URL = URL.applicationSupportDirectory.appending(
      path: "Playback", directoryHint: .isDirectory),
    preferences: AppPreferences,
    localURL: @escaping (PodcastEpisode) -> URL? = { _ in nil },
    episodeByID: @escaping (String) -> PodcastEpisode? = { _ in nil },
    downloadedEpisode: @escaping (String) -> PodcastEpisode? = { _ in nil },
    invalidateDownload: @escaping (PodcastEpisode, URL) -> Void = { _, _ in }
  ) {
    let engine = PodcastAudioEngine()
    self.engine = engine
    self.preferences = preferences
    videoPlayer = engine.player
    self.episodeByID = episodeByID
    self.localURL = localURL
    self.downloadedEpisode = downloadedEpisode
    self.invalidateDownload = invalidateDownload
    archive = PlaybackArchive(directory: directory)
    engine.onEvent = { [weak self] event in self?.handleEngineEvent(event) }
    system.onEvent = { [weak self] event in self?.handleSystemEvent(event) }
  }

  func restore() async {
    do {
      state = try await archive.load()
      preferences.migratePlayback(rate: state.rate, gain: state.defaultGain)
      showRates = state.showRates?.mapValues { Self.boundedRate($0) } ?? [:]
      showGains = state.showGains.mapValues { Self.boundedGain($0) }
      playedEpisodeIDs = Set(state.history.compactMap { $0.value.isPlayed ? $0.key : nil })
    } catch {
      canSave = false
      persistenceError =
        "Saved playback data couldn’t be read. New playback changes are stored for this session."
    }
    let metadataChanged = state.refreshMetadata(from: earlyMetadata.values)
    earlyMetadata.removeAll()
    showSelection()
    publishSnapshot()
    restored = true
    if metadataChanged { save(.snapshot) }
  }

  isolated deinit {
    operation?.cancel()
    deadline?.cancel()
    sleepTask?.cancel()
    bufferingDelay?.cancel()
  }

  var isRestored: Bool { restored }
  var defaultRate: Double { preferences.values.playbackRate }
  var defaultGain: Double { preferences.values.playbackGain }
  var position: Double { requestedPosition ?? confirmedPosition }
  var controlState: ControlState {
    if errorMessage != nil, phase == .unloaded { return .retry }
    if isBuffering { return .waiting }
    return isPlaybackRequested ? .pause : .play
  }
  var isGainAvailable: Bool { currentEpisode != nil && gainLimitation == nil }
  var hasShowGainOverride: Bool {
    guard let showID = currentEpisode?.showID else { return false }
    return showGains[showID] != nil
  }

  func showRate(for showID: PodcastShow.ID) -> Double? { showRates[showID] }
  func showGain(for showID: PodcastShow.ID) -> Double? { showGains[showID] }

  func playedAt(_ id: PodcastEpisode.ID) -> Date? {
    guard let item = state.history[id], item.isPlayed else { return nil }
    return item.playedAt ?? item.updatedAt
  }

  func hasUnfinishedContext(for id: PodcastEpisode.ID) -> Bool {
    guard state.history[id]?.isMarkedPlayed != true else { return false }
    return state.contexts.values.contains { $0.current?.episodeID == id && $0.position > 0 }
  }

  /// Whether an episode is the one loaded in the player. Playback state belongs to the
  /// episode wherever it appears. An occurrence only narrows the match inside the active
  /// context, where a playlist can list the same episode more than once.
  func isCurrent(_ episodeID: PodcastEpisode.ID, as occurrence: PlaybackOccurrence? = nil) -> Bool {
    guard currentEpisode?.id == episodeID else { return false }
    guard let occurrence, occurrence.context == context else { return true }
    return occurrence.entryID == currentEntryID
  }

  private func makeQueue() -> [PlaybackQueueItem] {
    guard let progress = state.current else { return [] }
    return progress.inserted.compactMap {
      entry(for: $0).map { PlaybackQueueItem(entry: $0, isManual: true) }
    }
      + progress.upcoming.compactMap {
        entry(for: $0).map { PlaybackQueueItem(entry: $0, isManual: false) }
      }
  }

  var recent: [PlaybackResumePoint] {
    _ = progressRevision
    return state.contexts.keys.compactMap { resumePoint(for: $0) }.sorted {
      $0.updatedAt > $1.updatedAt
    }
  }

  var continuations: [PlaybackContinuation] {
    _ = progressRevision
    let active = state.active
    let playing = isPlaybackRequested
    var items: [PlaybackContinuation] = state.contexts.compactMap { context, progress in
      guard let reference = progress.current,
        let episode = state.episodes[reference.episodeID],
        state.history[episode.id]?.isMarkedPlayed != true,
        progress.position > 0 || (context == active && playing)
      else { return nil }
      return PlaybackContinuation(
        entry: PlaybackEntry(episode: episode, id: reference.id), position: progress.position,
        updatedAt: progress.updatedAt, context: context
      )
    }

    // A show or playlist can advance while earlier episodes still have listening progress.
    let represented = Set(items.map { $0.episode.id })
    for (id, record) in state.history where !record.isPlayed && !represented.contains(id) {
      guard let position = record.savedProgress?.position, position > 0,
        let episode = state.episodes[id]
      else { continue }
      items.append(
        PlaybackContinuation(
          entry: PlaybackEntry(episode: episode), position: position, updatedAt: record.updatedAt,
          context: nil
        ))
    }
    return items.sorted { $0.updatedAt > $1.updatedAt }
  }

  var history: [PlaybackHistoryEntry] {
    _ = historyRevision
    return state.history.compactMap { id, record in
      guard record.hiddenFromHistory != true else { return nil }
      return episode(for: id).map {
        PlaybackHistoryEntry(
          episode: $0, updatedAt: record.updatedAt, isPlayed: record.isPlayed,
          position: record.position
        )
      }
    }.sorted { $0.updatedAt > $1.updatedAt }
  }

  func resumePoint(for context: PlaybackContextID) -> PlaybackResumePoint? {
    _ = progressRevision
    guard let progress = state.contexts[context], let item = progress.current,
      let entry = entry(for: item)
    else {
      return nil
    }
    return PlaybackResumePoint(
      context: context, entry: entry, position: progress.position, updatedAt: progress.updatedAt)
  }

  func play(_ episode: PodcastEpisode, resumingAt savedPosition: Double? = nil) {
    guard restored else { return }
    let context = PlaybackContextID.episode(episode.id)
    if savedPosition == nil, state.contexts[context]?.current?.episodeID == episode.id {
      state.remember(episode)
      resume(context: context)
    } else {
      checkpoint()
      _ = state.start(
        context, entries: [PlaybackEntry(episode: episode)], startingAt: episode.id,
        position: savedPosition ?? state.history[episode.id]?.position ?? 0
      )
      activateSelection(autoplay: true)
    }
  }

  func play(context: PlaybackContextID, entries: [PlaybackEntry], startingAt id: String) {
    guard restored, let entry = entries.first(where: { $0.id == id }) else { return }
    if let saved = state.contexts[context]?.current, saved.id == entry.id,
      saved.episodeID == entry.episode.id
    {
      resume(context: context, entries: entries)
      return
    }
    checkpoint()
    let position: Double
    if case .show = context {
      position = savedProgress(for: entry.episode)?.position ?? 0
    } else {
      position = 0
    }
    guard state.start(context, entries: entries, startingAt: id, position: position) else { return }
    activateSelection(autoplay: true)
  }

  func resume(context: PlaybackContextID, entries: [PlaybackEntry]? = nil) {
    guard state.contexts[context]?.current != nil else { return }
    checkpoint()
    let switching = state.active != context
    guard state.resume(context) else { return }
    if let entries { _ = state.updateContinuation(for: context, entries: entries) }
    if switching {
      activateSelection(autoplay: true)
    } else {
      saveSnapshot()
      beginPlayback()
    }
  }

  func updateContinuation(for context: PlaybackContextID, entries: [PlaybackEntry]) {
    if state.updateContinuation(for: context, entries: entries) { saveSnapshot() }
  }

  var trackedEpisodeIDs: Set<PodcastEpisode.ID> { Set(state.episodes.keys) }

  func episodeReferences(for showID: PodcastShow.ID) -> [PodcastEpisode] {
    state.episodes.values.filter { $0.showID == showID }
  }

  func refreshEpisodeMetadata(from episodes: some Sequence<PodcastEpisode>) {
    guard restored else {
      for episode in episodes { earlyMetadata[episode.id] = episode }
      return
    }
    if state.refreshMetadata(from: episodes) { saveSnapshot() }
  }

  func latestEpisode(for episode: PodcastEpisode) -> PodcastEpisode {
    _ = progressRevision
    return state.episodes[episode.id] ?? episodeByID(episode.id) ?? episode
  }

  func removeContext(_ context: PlaybackContextID, continueEpisode: Bool = false) {
    guard state.contexts[context] != nil else { return }
    let isCurrent = state.active == context
    if isCurrent { checkpoint() }
    let shouldPlay = isPlaybackRequested
    state.removeContext(context)
    if isCurrent {
      if continueEpisode, let episode = currentEpisode {
        _ = state.start(
          .episode(episode.id), entries: [PlaybackEntry(episode: episode)], startingAt: episode.id,
          position: confirmedPosition
        )
      }
      activateSelection(autoplay: shouldPlay && continueEpisode)
    } else {
      saveSnapshot()
    }
  }

  func playNext(_ episode: PodcastEpisode) {
    enqueue(episode, first: true)
  }

  func canPlayNext(from feed: PodcastFeed) -> Bool {
    feed.episodes.contains(where: isNextCandidate)
  }

  func playNext(from feed: PodcastFeed, in order: EpisodeOrder) {
    guard restored, let episode = feed.episodes(in: order).first(where: isNextCandidate) else {
      return
    }
    if let existing = queue.first(where: { $0.entry.episode.id == episode.id }) {
      guard existing.id != queue.first?.id else { return }
      _ = state.removeQueueItem(existing.id)
    }
    playNext(episode)
  }

  func addToQueue(_ episode: PodcastEpisode) {
    enqueue(episode, first: false)
  }

  func moveQueueItems(fromOffsets: IndexSet, toOffset: Int) {
    if state.moveQueueItems(fromOffsets: fromOffsets, toOffset: toOffset) { saveSnapshot() }
  }

  func removeQueueItem(_ id: String) {
    if state.removeQueueItem(id) { saveSnapshot() }
  }

  func selectQueueItem(_ id: String) {
    checkpoint()
    if state.advance(to: id) { activateSelection(autoplay: true) }
  }

  func skipToNextEpisode() {
    checkpoint()
    if state.advance() { activateSelection(autoplay: isPlaybackRequested) }
  }

  func isPlayed(_ episode: PodcastEpisode) -> Bool {
    playedEpisodeIDs.contains(episode.id)
  }

  func savedProgress(
    for episode: PodcastEpisode, in context: PlaybackContextID? = nil
  ) -> EpisodePlaybackProgress? {
    _ = progressRevision
    let saved = state.history[episode.id]?.savedProgress
    if let context, let checkpoint = state.contexts[context],
      checkpoint.current?.id == episode.id, checkpoint.current?.episodeID == episode.id
    {
      return EpisodePlaybackProgress(position: checkpoint.position, duration: saved?.duration)
    }
    return saved
  }

  func setPlayed(_ played: Bool, for episode: PodcastEpisode) {
    setPlayed(played, for: [episode], addToHistory: true)
  }

  func setPlayed(_ played: Bool, for episodes: [PodcastEpisode], addToHistory: Bool = false) {
    guard restored else { return }
    var updated = playedEpisodeIDs
    let date = Date.now
    for episode in episodes where updated.contains(episode.id) != played {
      state.setPlayed(played, for: episode, addToHistory: addToHistory, now: date)
      if played {
        updated.insert(episode.id)
      } else {
        updated.remove(episode.id)
      }
    }
    guard updated != playedEpisodeIDs else { return }
    playedEpisodeIDs = updated
    saveSnapshot()
  }

  func removeFromHistory(_ episode: PodcastEpisode) {
    guard state.setHistoryHidden(true, for: episode.id) else { return }
    if currentEpisode?.id == episode.id { restoresHistoryOnPlayback = false }
    saveSnapshot()
  }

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
    guard seconds.isFinite, currentEpisode != nil else { return }
    let target = clampedPosition(seconds)
    if phase == .ready, let seconds = engine.position {
      confirmedPosition = clampedPosition(seconds)
    }
    switch phase {
    case .unloaded, .loading:
      requestedPosition = target
    case .seeking, .ready:
      errorMessage = nil
      seekLoadedItem(to: target)
    }
  }

  func skip(by interval: Double) {
    seek(to: position + interval)
  }

  func setRate(_ rate: Double) {
    if let showID = currentEpisode?.showID, showRates[showID] != nil {
      setShowRate(rate, for: showID)
    } else {
      setDefaultRate(rate)
    }
  }

  func setDefaultRate(_ value: Double) {
    let bounded = Self.boundedRate(value)
    guard restored, bounded != defaultRate else { return }
    preferences.setPlaybackRate(bounded)
    refreshRate()
  }

  func setShowRate(_ value: Double?, for showID: PodcastShow.ID) {
    let bounded = value.map(Self.boundedRate)
    guard restored, showRates[showID] != bounded else { return }
    showRates[showID] = bounded
    state.showRates = showRates.isEmpty ? nil : showRates
    if currentEpisode?.showID == showID { refreshRate() }
    save(.snapshot)
  }

  private func refreshRate() {
    let effective = currentEpisode.flatMap { showRates[$0.showID] } ?? defaultRate
    guard rate != effective else { return }
    rate = effective
    engine.setRate(effective)
    publishNowPlaying()
  }

  func setSleepTimer(after interval: Duration) {
    guard currentEpisode != nil, interval > .zero else { return }
    let clock = ContinuousClock()
    let expires = clock.now.advanced(by: interval)
    sleepTask?.cancel()
    sleepTimer = .scheduled(expires)
    sleepTask = Task { [weak self] in
      do {
        try await clock.sleep(until: expires)
      } catch {
        return
      }
      guard !Task.isCancelled, let self, self.sleepTimer == .scheduled(expires) else { return }
      self.sleepTask = nil
      self.sleepTimer = nil
      self.pause()
    }
  }

  func sleepAtEpisodeEnd() {
    guard currentEpisode != nil else { return }
    clearSleepTimer()
    sleepTimer = .endOfEpisode
  }

  func clearSleepTimer() {
    sleepTask?.cancel()
    sleepTask = nil
    sleepTimer = nil
  }

  func setGain(_ decibels: Double) {
    gain = Self.boundedGain(decibels)
    applyGain()
  }

  func setDefaultGain(_ decibels: Double) {
    let bounded = Self.boundedGain(decibels)
    guard restored, bounded != defaultGain else { return }
    preferences.setPlaybackGain(bounded)
    if !hasShowGainOverride { setGain(bounded) }
  }

  func applyAudioPreferences(from previous: AppPreferences.Values) {
    guard restored else { return }
    if previous.playbackRate != defaultRate { refreshRate() }
    if previous.playbackGain != defaultGain, !hasShowGainOverride { setGain(defaultGain) }
  }

  func saveGainForCurrentShow() {
    guard let showID = currentEpisode?.showID else { return }
    setShowGain(gain, for: showID)
  }

  func clearGainForCurrentShow() {
    guard let showID = currentEpisode?.showID else { return }
    setShowGain(nil, for: showID)
  }

  func setShowGain(_ value: Double?, for showID: PodcastShow.ID) {
    let bounded = value.map(Self.boundedGain)
    guard restored, showGains[showID] != bounded else { return }
    showGains[showID] = bounded
    state.showGains[showID] = bounded
    if currentEpisode?.showID == showID { setGain(bounded ?? defaultGain) }
    save(.snapshot)
  }

  func checkpoint() {
    if phase == .ready, let seconds = engine.position {
      confirmedPosition = clampedPosition(seconds)
    }
    persistPosition(publish: true)
  }

  func flushSaves() async {
    await archive.flush()
  }

  private func isNextCandidate(_ episode: PodcastEpisode) -> Bool {
    episode.id != currentEpisode?.id && !isPlayed(episode)
  }

  private func enqueue(_ episode: PodcastEpisode, first: Bool) {
    guard restored else { return }
    if state.enqueue(episode, first: first) {
      saveSnapshot()
    } else {
      // Queueing from a fresh install makes the first item ready to start.
      _ = state.start(
        .episode(episode.id), entries: [PlaybackEntry(episode: episode)], startingAt: episode.id)
      activateSelection(autoplay: false)
    }
  }

  private func episode(for id: String) -> PodcastEpisode? {
    state.episodes[id] ?? episodeByID(id) ?? downloadedEpisode(id)
  }

  private func entry(for reference: PlaybackReference) -> PlaybackEntry? {
    episode(for: reference.episodeID).map { PlaybackEntry(episode: $0, id: reference.id) }
  }

  private func showSelection() {
    currentEpisode = state.current?.current.flatMap { episode(for: $0.episodeID) }
    currentEntryID = state.current?.current?.id
    context = currentEpisode == nil ? nil : state.active
    // A publisher’s estimated duration may be shorter than the measured media.
    // Keep the saved time until the actual item supplies its duration.
    let saved = state.current?.position ?? 0
    confirmedPosition = saved.isFinite ? min(Self.maximumPosition, max(0, saved)) : 0
    let savedDuration = currentEpisode.flatMap { savedProgress(for: $0)?.duration }
    duration =
      (Self.validDuration(savedDuration) ?? Self.validDuration(currentEpisode?.duration))
      .map { max($0, confirmedPosition) } ?? 0
    gain = currentEpisode.flatMap { showGains[$0.showID] } ?? defaultGain
    refreshRate()
    refreshGainAvailability()
  }

  private func activateSelection(autoplay: Bool) {
    if sleepTimer == .endOfEpisode { clearSleepTimer() }
    stopMedia()
    errorMessage = nil
    resumeAfterInterruption = false
    showSelection()
    state.compact()
    saveSnapshot()
    if autoplay, currentEpisode != nil {
      beginPlayback()
    } else if currentEpisode == nil {
      clearSleepTimer()
      engine.releaseSession()
    }
  }

  private func beginPlayback(restoreHistory: Bool = true) {
    guard let currentEpisode else { return }
    resumeAfterInterruption = false
    errorMessage = nil
    if !isPlaybackRequested {
      restoresHistoryOnPlayback =
        restoreHistory && state.history[currentEpisode.id]?.hiddenFromHistory == true
    }
    isPlaybackRequested = true
    switch phase {
    case .unloaded:
      let episode = episode(for: currentEpisode.id) ?? currentEpisode
      startLoading(episode)
    case .loading, .seeking:
      if phase == .loading, activeLocalURL != nil {
        engine.prepareSessionInParallel()
      }
      refreshTransport()
    case .ready:
      startReadyItem()
    }
  }

  private func startLoading(_ episode: PodcastEpisode, useDownload: Bool = true) {
    let token = beginOperation()
    phase = .loading
    let offlineEdition = downloadedEpisode(episode.id) ?? episode
    let downloaded = useDownload ? localURL(offlineEdition) : nil
    let selected = downloaded == nil ? episode : offlineEdition
    currentEpisode = selected
    activeLocalURL = downloaded
    if downloaded != nil { engine.prepareSessionInParallel() }
    let engine = self.engine
    let initialGain = gain
    system.setEpisode(selected)
    refreshTransport()
    operation = Task { [weak self] in
      do {
        if let downloaded {
          do {
            try await engine.load(downloaded, gain: initialGain)
          } catch {
            try Task.checkCancellation()
            guard let self, self.generation == token else { return }
            engine.unload()
            engine.releaseSession()
            self.invalidateDownload(offlineEdition, downloaded)
            self.activeLocalURL = nil
            let latest = self.episode(for: episode.id) ?? episode
            self.currentEpisode = latest
            self.system.setEpisode(latest)
            try await engine.load(latest.audioURL, gain: initialGain)
          }
        } else {
          try await engine.load(episode.audioURL, gain: initialGain)
        }
        guard !Task.isCancelled, let self, self.generation == token else { return }
        self.loadedItem()
      } catch {
        guard !Task.isCancelled, let self, self.generation == token else { return }
        self.fail("This episode couldn’t be opened. Check your connection and try again.")
      }
    }
  }

  private func loadedItem() {
    completeOperation()
    phase = .ready
    duration = engine.duration ?? duration
    resetGainProbe()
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
        self.fail("The audio output couldn’t be started. Try playing the episode again.")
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
        self.persistPosition(force: true, publish: true)
      } else {
        self.errorMessage = "Couldn’t move to that position. Try seeking again."
      }
      self.startReadyItem()
    }
  }

  private func beginOperation() -> UUID {
    operation?.cancel()
    deadline?.cancel()
    let token = UUID()
    generation = token
    deadline = Task { [weak self] in
      try? await Task.sleep(for: .seconds(30))
      guard !Task.isCancelled, let self, self.generation == token else { return }
      self.fail("The episode took too long to respond. Check your connection and try again.")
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
    restoresHistoryOnPlayback = false
    requestedPosition = nil
    phase = .unloaded
    engine.unload()
    activeLocalURL = nil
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

  private func handleEngineEvent(_ event: PodcastAudioEngine.Event) {
    switch event {
    case .clock:
      guard phase == .ready, let seconds = engine.position else { return }
      duration = engine.duration ?? duration
      confirmedPosition = clampedPosition(seconds)
      refreshGainAvailability()
      if ContinuousClock.now - lastCheckpoint >= .seconds(5) { persistPosition() }
    case .transport:
      refreshTransport()
    case .finished:
      guard phase == .ready || phase == .seeking else { return }
      let shouldPlay = isPlaybackRequested && sleepTimer != .endOfEpisode
      guard let episodeID = currentEpisode?.id, state.advance(completed: true) else { return }
      if !playedEpisodeIDs.contains(episodeID) { playedEpisodeIDs.insert(episodeID) }
      activateSelection(autoplay: shouldPlay)
    case .failed:
      if phase == .ready || phase == .seeking {
        if let episode = currentEpisode, let file = activeLocalURL {
          invalidateDownload(episode, file)
          if isPlaybackRequested {
            checkpoint()
            stopMedia()
            isPlaybackRequested = true
            errorMessage = nil
            startLoading(self.episode(for: episode.id) ?? episode, useDownload: false)
            return
          }
        }
        fail("Playback stopped unexpectedly. Check your connection and try again.")
      }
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
      if shouldResume { beginPlayback(restoreHistory: false) }
    case .mediaReset:
      checkpoint()
      resumeAfterInterruption = false
      stopMedia()
      engine.rebuildPlayer()
      videoPlayer = engine.player
    }
  }

  private func refreshTransport() {
    isPlaying = isPlaybackRequested && phase == .ready && engine.isPlaying
    if isPlaying, restoresHistoryOnPlayback {
      restoresHistoryOnPlayback = false
      if let currentEpisode, state.setHistoryHidden(false, for: currentEpisode.id) {
        saveSnapshot()
      }
    }
    if isPlaybackRequested && !isPlaying {
      if !isBuffering, bufferingDelay == nil {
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
    if isPlaying {
      if gainProbeStarted == nil { gainProbeStarted = .now }
    } else {
      gainProbeStarted = nil
    }
    refreshGainAvailability()
    publishNowPlaying()
  }

  private func clearBuffering() {
    bufferingDelay?.cancel()
    bufferingDelay = nil
    isBuffering = false
  }

  private func publishNowPlaying() {
    system.update(position: confirmedPosition, duration: duration, rate: rate, playing: isPlaying)
  }

  private func resetGainProbe() {
    tapBaseline = engine.gainTap?.bufferCount ?? 0
    gainProbeStarted = isPlaying ? .now : nil
    gainProbeExpired = false
    refreshGainAvailability()
    applyGain()
  }

  private func refreshGainAvailability() {
    let limitation: String?
    if engine.usesAirPlay {
      limitation = "Gain is unavailable on AirPlay. Adjust volume on your output device."
    } else if phase == .ready || phase == .seeking {
      if let tap = engine.gainTap {
        if tap.bufferCount != tapBaseline {
          gainProbeExpired = false
        } else if let start = gainProbeStarted, ContinuousClock.now - start >= .seconds(4) {
          gainProbeExpired = true
        }
        limitation =
          tap.hasUnsupportedFormat || gainProbeExpired
          ? "Gain is unavailable for this source on the current output." : nil
      } else {
        limitation = "Gain is unavailable for this source."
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

  private func persistPosition(force: Bool = false, publish: Bool = false) {
    guard let progress = state.current, let id = progress.current?.episodeID else { return }
    let changed = force || abs(progress.position - confirmedPosition) >= 0.05
    if changed {
      let newHistory = state.history[id] == nil
      guard state.checkpoint(confirmedPosition, duration: Self.validDuration(duration)) else {
        return
      }
      if newHistory && !publish { historyRevision &+= 1 }
    }
    if publish {
      progressRevision &+= 1
      historyRevision &+= 1
    }
    guard changed || persistenceError != nil else { return }
    lastCheckpoint = .now
    save(.checkpoint)
  }

  private func saveSnapshot() {
    publishSnapshot()
    save(.snapshot)
  }

  private func publishSnapshot() {
    let next = makeQueue()
    if queue != next { queue = next }
    progressRevision &+= 1
    historyRevision &+= 1
  }

  private func save(_ kind: PlaybackArchive.WriteKind) {
    guard canSave else { return }
    archive.enqueue(state, as: kind) { [weak self] result in
      switch result {
      case .success:
        self?.persistenceError = nil
      case .failure:
        self?.persistenceError =
          kind == .snapshot
          ? "Playback changes couldn’t be saved." : "Playback progress couldn’t be saved."
      }
    }
  }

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
