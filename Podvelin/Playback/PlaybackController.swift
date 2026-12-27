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
  /// How long before an episode ends the next one starts loading.
  private static let preloadInterval = 60.0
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
  /// Why the stream doesn't load now, though what's loaded of it may still play.
  private var streamTrouble: StreamCache.Trouble?
  private(set) var errorMessage: String?
  private(set) var persistenceError: String?
  private(set) var gainLimitation: String?
  private(set) var activeLocalURL: URL?
  /// The media the player loaded. A feed refresh or a finished download can change the
  /// episode's media without changing what plays.
  private(set) var loadedEdition: TranscriptMediaEdition?
  /// That media, once it's ready to play.
  private(set) var loadedAsset: AVURLAsset?
  private(set) var videoPlayer: AVPlayer
  private var confirmedPosition = 0.0
  private var requestedPosition: Double?
  /// The media a queued transcript seek was timed against. The seek is dropped if other
  /// media loads, as when an unreadable download falls back to the stream.
  @ObservationIgnored private var requestedEdition: TranscriptMediaEdition?

  @ObservationIgnored private let engine: PodcastAudioEngine
  @ObservationIgnored private let streams: StreamCache
  @ObservationIgnored private let preloader: StreamPreloader
  @ObservationIgnored private let system = PlaybackSystemControls()
  @ObservationIgnored private let preferences: AppPreferences
  @ObservationIgnored private let localFile: (Episode) -> URL?
  @ObservationIgnored private let invalidateDownload: (Episode, URL) -> Void
  @ObservationIgnored private var phase = MediaPhase.unloaded
  @ObservationIgnored private var resumeAfterInterruption = false
  @ObservationIgnored private var operation: Task<Void, Never>?
  @ObservationIgnored private var deadline: Task<Void, Never>?
  @ObservationIgnored private var bufferingDelay: Task<Void, Never>?
  /// How long playback waits, as for a connection, and goes on by itself. Much later, its sound
  /// could come as a surprise.
  @ObservationIgnored var patience = Duration.seconds(15 * 60)
  @ObservationIgnored private var patienceDeadline: Task<Void, Never>?
  /// How long playback waits for a publisher that answers with errors.
  @ObservationIgnored var publisherPatience = Duration.seconds(30)
  @ObservationIgnored private var publisherDeadline: Task<Void, Never>?
  @ObservationIgnored private var episodeDetails: Task<Void, Never>?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var lastCheckpoint = ContinuousClock.now
  @ObservationIgnored private var gainProbe = GainProbe()

  init(
    queue: PlaybackQueue, preferences: AppPreferences, streams: StreamCache = StreamCache(),
    localFile: @escaping (Episode) -> URL? = { _ in nil },
    invalidateDownload: @escaping (Episode, URL) -> Void = { _, _ in }
  ) {
    let engine = PodcastAudioEngine(streams: streams)
    self.engine = engine
    self.streams = streams
    preloader = StreamPreloader(streams: streams)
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
    patienceDeadline?.cancel()
    publisherDeadline?.cancel()
    episodeDetails?.cancel()
  }

  var defaultRate: Double { preferences.values.playbackRate }
  var defaultGain: Double { preferences.values.playbackGain }
  var position: Double { requestedPosition ?? confirmedPosition }
  /// Whether playback stopped for lack of a connection, and goes on once there's one.
  var isWaitingForConnection: Bool { isBuffering && streamTrouble == .connection }
  var controlState: ControlState {
    if errorMessage != nil, phase == .unloaded { return .retry }
    if isBuffering { return .waiting }
    return isPlaybackRequested ? .pause : .play
  }
  var isGainAvailable: Bool { currentEpisode != nil && gainLimitation == nil }
  var hasShowGainOverride: Bool { currentEpisode?.show?.gain != nil }

  /// Whether an episode is the one loaded in the player.
  func isCurrent(_ episodeID: String) -> Bool { currentEpisode?.id == episodeID }

  /// Whether the player has a control's target loaded, so the control shows and does what
  /// the player does.
  ///
  /// A row for an episode stands for the episode wherever it plays, except that inside the
  /// playing show or playlist, which can list it twice, only its own occurrence matches. A
  /// place or a Continue Playing item matches only its own context: the same episode loaded
  /// from elsewhere is a different place, with its own position and upcoming episodes.
  func isLoaded(_ target: PlaybackTarget) -> Bool {
    switch target {
    case .episode(let episode):
      return isCurrent(episode.id)
    case .occurrence(let episode, let occurrence):
      guard isCurrent(episode.id) else { return false }
      return occurrence.context != context || occurrence.entryID == currentEntryID
    case .continuation(let continuation):
      guard let occurrence = continuation.occurrence else {
        return isCurrent(continuation.episode.id)
      }
      return occurrence.context == context && occurrence.entryID == currentEntryID
    case .queued(let item):
      // An episode you queued plays on its own once chosen.
      guard item.isManual else { return item.id == currentEntryID }
      return context == .episode(item.entry.episode.id)
    case .place(let place):
      return place == context && currentEpisode != nil
    }
  }

  /// The play control of a target: the player's while it's loaded, otherwise Play.
  func controlState(for target: PlaybackTarget) -> ControlState {
    isLoaded(target) ? controlState : .play
  }

  /// Where a target is: the playing position while it's loaded, otherwise where it starts.
  func position(of target: PlaybackTarget) -> Double {
    if isLoaded(target) { return position }
    switch target {
    case .episode(let episode): return queue.startPosition(for: episode)
    case .occurrence(let episode, let occurrence):
      return queue.startPosition(for: episode, as: occurrence)
    case .continuation(let continuation): return continuation.position
    case .queued(let item): return queue.startPosition(for: item.entry.episode)
    case .place(let context): return queue.resumePoint(for: context)?.position ?? 0
    }
  }

  /// Whether the episode is loaded with media of an edition, or will load it when played.
  /// A transcript's times only apply to the edition it was made for.
  func isCurrent(_ episodeID: String, playing edition: TranscriptMediaEdition) -> Bool {
    guard isCurrent(episodeID) else { return false }
    return loadedEdition.map { $0.matches(edition) } ?? true
  }

  /// Whether a show's or playlist's play button resumes its place rather than starting it.
  /// It reads the stored place, so a view showing it doesn't follow the playing time.
  func resumes(_ context: PlaybackContextID) -> Bool {
    queue.resumePoint(for: context) != nil
  }

  /// Whether a show's Play resumes its place. A show that plays from its latest episode resumes
  /// only one you've started. One it only moved on to gives way to the latest, unless it's
  /// playing or trying to.
  func resumes(_ show: Show, in order: EpisodeOrder) -> Bool {
    let place = PlaybackContextID.show(show.id)
    guard let point = queue.resumePoint(for: place) else { return false }
    return !show.playsFromLatest(in: order) || point.position > 0
      || (isLoaded(.place(place)) && controlState != .play)
  }

  /// A context's place as it stands: at the playing position while the player has it.
  func resumePoint(for context: PlaybackContextID) -> PlaybackResumePoint? {
    guard var point = queue.resumePoint(for: context) else { return nil }
    if isLoaded(.place(context)) { point.position = position }
    return point
  }

  // MARK: Starting playback

  /// Plays an episode on its own, where you last listened to it.
  func play(_ episode: Episode) {
    play(
      context: .episode(episode.id), entries: [PlaybackEntry(episode: episode)],
      startingAt: episode.id)
  }

  /// Plays an occurrence where it starts: its context's place when that holds it, otherwise
  /// the episode's latest progress.
  func play(context: PlaybackContextID, entries: [PlaybackEntry], startingAt id: String) {
    guard let entry = entries.first(where: { $0.id == id }) else { return }
    play(entry, in: context, entries: entries)
  }

  /// Plays an occurrence where it starts. Without the context's entries, what follows it waits
  /// for `updateContinuation`, so it starts before they're read.
  func play(
    _ entry: PlaybackEntry, in context: PlaybackContextID, entries: [PlaybackEntry]? = nil
  ) {
    if queue.resumePoint(for: context)?.entry.reference == entry.reference {
      resume(context: context, entries: entries)
      return
    }
    checkpoint()
    guard queue.start(context, entries: entries ?? [entry], startingAt: entry.id) else { return }
    activateSelection(autoplay: true)
  }

  func resume(context: PlaybackContextID, entries: [PlaybackEntry]? = nil) {
    guard queue.record(for: context)?.state.current != nil else { return }
    checkpoint()
    let switching = queue.activeContext != context
    guard queue.resume(context) else { return }
    if let entries {
      queue.updateContinuation(for: context, entries: PlaybackSequence(entries))
    }
    if switching {
      activateSelection(autoplay: true)
    } else {
      save()
      beginPlayback()
    }
  }

  func updateContinuation(
    for context: PlaybackContextID, entries: @autoclosure () -> PlaybackSequence
  ) {
    if queue.updateContinuation(for: context, entries: entries()) { save() }
  }

  func removeContext(_ context: PlaybackContextID, continueEpisode: Bool = false) {
    guard queue.record(for: context) != nil else { return }
    let isActive = queue.activeContext == context
    if isActive { checkpoint() }
    // The queue goes on without what played before it, ready to start.
    if isActive, !continueEpisode, !queue.queuedItems.isEmpty { _ = queue.advance() }
    queue.removeContext(context)
    guard isActive else {
      save()
      return
    }
    if continueEpisode, let episode = currentEpisode {
      // The episode keeps playing as it was, now on its own.
      queue.start(episode, position: confirmedPosition)
      self.context = queue.activeContext
      currentEntryID = queue.current?.id
      save()
      return
    }
    activateSelection(autoplay: false)
  }

  // MARK: Queue

  func playNext(_ episode: Episode) { enqueue(episode, first: true) }
  func addToQueue(_ episode: Episode) { enqueue(episode, first: false) }

  /// Queues an episode of the show: its latest unplayed one, or in a show that plays in
  /// sequence the one its Play starts, or the one after it when that's playing.
  func playNext(from show: Show, in order: EpisodeOrder) {
    if let next = nextEpisode(of: show, in: order) { playNext(next) }
  }

  func nextEpisode(of show: Show, in order: EpisodeOrder) -> Episode? {
    let place = PlaybackContextID.show(show.id)
    let isNext = { (episode: Episode) in !episode.isPlayed && episode.id != self.currentEpisode?.id
    }
    let candidates: [() -> Episode?] = [
      { self.queue.resumePoint(for: place)?.entry.episode ?? show.startingEpisode(in: order) },
      { self.queue.following(in: place) },
      {
        // It plays on its own, so the show has no place after it.
        guard let current = self.currentEpisode, current.showID == show.id else { return nil }
        return show.episodes(in: order).drop { $0 !== current }.first(where: isNext)
      },
    ]
    let inSequence = show.playsFromLatest(in: order) ? [] : candidates
    return inSequence.lazy.compactMap { $0() }.first(where: isNext)
      ?? show.episodes(in: order, filter: .unplayed, limit: 2).first(where: isNext)
  }

  /// Whether the show has an unplayed episode to queue. It only counts them, as a serial show's
  /// sequence would need them all read.
  func canPlayNext(from show: Show) -> Bool {
    let playing = currentEpisode.map {
      $0.showID == show.id && $0.isListedInFeed && !$0.isPlayed
    }
    return show.listedEpisodeCount(matching: .unplayed) > (playing == true ? 1 : 0)
  }

  /// Takes an episode that isn't playing off Continue Playing until you play it again. It stays
  /// where you left it.
  func removeFromContinuePlaying(_ episode: Episode) {
    guard !isCurrent(episode.id) || !isPlaybackRequested else { return }
    episode.isRemovedFromContinuePlaying = true
    save()
  }

  func reorderQueue(to order: [String]) {
    if queue.reorderQueue(to: order) { save() }
  }

  func removeQueueItem(_ id: String) {
    if queue.removeQueueItem(id) { save() }
  }

  func clearQueue() {
    if queue.clearUpNext() { save() }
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
      queue.start(episode)
      activateSelection(autoplay: false)
    }
  }

  /// Follows episodes you just marked played or unplayed. Ones marked played leave the queue,
  /// and the player moves on from one, as when it finishes. Marking starts an episode over, so
  /// shows and playlists forget their places in it too. One still in progress was unplayed
  /// already, and keeps them.
  func episodesMarked(_ episodes: [Episode], played: Bool) {
    if played {
      queue.dequeue(episodes)
      if let currentEpisode, episodes.contains(where: { $0 === currentEpisode }) { moveOn() }
    }
    queue.forgetPlaces(in: episodes.filter { $0.progress == 0 })
    save()
  }

  /// Takes in where you got to in an episode on the watch, unless you listened to it here
  /// since or it plays here now. The player shows the new place, and an episode you finished
  /// is done here too.
  func listenedOnWatch(_ record: WatchListening) {
    guard let episode = queue.episode(id: record.episodeID),
      !isCurrent(episode.id) || !isPlaybackRequested
    else { return }
    let duration = Self.validDuration(record.duration)
    if record.isFinished {
      guard episode.lastActivity < record.date else { return }
      if let duration { episode.measuredDuration = duration }
      episode.finish(at: record.date)
      episodesMarked([episode], played: true)
      removeStreams(of: [episode])
    } else if queue.recordListening(
      to: episode, at: record.position, duration: duration, on: record.date)
    {
      if isCurrent(episode.id) {
        activateSelection(autoplay: false)
      } else {
        save()
      }
    }
  }

  /// Loads the next episode after one that's done, playing it unless the sleep timer ends
  /// with this one. Nobody may be looking, so without a connection it waits for one, where an
  /// episode you play yourself says so at once.
  private func moveOn() {
    let shouldPlay = isPlaybackRequested && !sleepTimer.stopsAtEpisodeEnd
    _ = queue.advance()
    activateSelection(autoplay: shouldPlay, waitsForConnection: true)
  }

  /// Shortly before the episode ends, starts loading the next one's stream, so it follows
  /// without a pause. What's next can still change, and is looked up again until then.
  private func preloadNext() {
    let remaining = (duration - confirmedPosition) / rate
    guard isPlaying, duration > 0, remaining <= Self.preloadInterval,
      !sleepTimer.stopsAtEpisodeEnd, let (episode, position) = queue.next, episode.keepsStream,
      localFile(episode) == nil
    else {
      preloader.load(nil)
      return
    }
    preloader.load(
      StreamPreloader.Target(
        source: episode.audioURL, listedType: episode.audioMediaType, position: position))
  }

  /// Removes what's kept of streams. An episode streams once until it's played.
  func removeStreams(of episodes: [Episode]) {
    let sources = episodes.filter(\.keepsStream).map(\.audioURL)
    guard !sources.isEmpty else { return }
    Task { [streams] in await streams.remove(sources) }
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

  /// Pauses, or stops waiting to play. An episode that's loading or moving to a time
  /// finishes doing so without playing, keeping its place and any skip on the way.
  func pause() {
    resumeAfterInterruption = false
    isPlaybackRequested = false
    if phase == .ready || phase == .seeking { engine.pause() }
    checkpoint()
    refreshTransport()
  }

  func seek(to seconds: Double) {
    seek(to: seconds, timedTo: nil)
  }

  /// Plays the episode, with `play` if it isn't loaded, from a time in one edition of its
  /// media, as from a transcript. A time for other media would land in the wrong place,
  /// so it's dropped.
  func seek(
    _ episode: Episode, to time: Double, in edition: TranscriptMediaEdition,
    playing play: () -> Void
  ) {
    if isCurrent(episode.id), !isCurrent(episode.id, playing: edition) { return }
    if !isCurrent(episode.id) { play() }
    guard isCurrent(episode.id) else { return }
    seek(to: time, timedTo: edition)
    if !isPlaybackRequested { beginPlayback() }
  }

  private func seek(to seconds: Double, timedTo edition: TranscriptMediaEdition?) {
    guard seconds.isFinite, currentEpisode != nil else { return }
    let target = clampedPosition(seconds)
    if phase == .ready, let seconds = engine.position {
      confirmedPosition = clampedPosition(seconds)
    }
    switch phase {
    case .unloaded where edition == nil:
      // With no media to move, the place itself moves.
      requestedPosition = nil
      confirmedPosition = target
      persistPosition()
      publishNowPlaying()
    case .unloaded, .loading:
      // The media goes there once loaded. A transcript's time waits to see which media loads.
      requestedPosition = target
      requestedEdition = edition
      publishNowPlaying()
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

  /// Moves to the next speed, and from the fastest back to the slowest, for a button that
  /// steps through them as CarPlay's does.
  func stepRate() {
    setRate(Self.rates.first { $0 > rate } ?? Self.rates[0])
  }

  /// Moves to the next speed faster or slower, as a swipe across Now Playing's speed button
  /// does, staying at the fastest and the slowest.
  func adjustRate(faster: Bool) {
    let next = faster ? Self.rates.first { $0 > rate } : Self.rates.last { $0 < rate }
    if let next { setRate(next) }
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
    // The player also reports its start, before anything has played.
    guard currentEpisode != nil, confirmedPosition > 0 else { return }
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
    // The Lock Screen and the car show what's selected, so its controls can start it.
    if let currentEpisode {
      system.setEpisode(currentEpisode.metadata)
    } else {
      system.clear()
    }
    refreshRate()
    refreshGainAvailability()
    publishNowPlaying()
  }

  private func activateSelection(autoplay: Bool, waitsForConnection: Bool = false) {
    if sleepTimer.stopsAtEpisodeEnd { sleepTimer.cancel() }
    stopMedia()
    errorMessage = nil
    resumeAfterInterruption = false
    showSelection()
    save()
    if autoplay, currentEpisode != nil {
      beginPlayback(waitsForConnection: waitsForConnection)
    } else if currentEpisode == nil {
      sleepTimer.cancel()
      engine.releaseSession()
    }
  }

  private func beginPlayback(waitsForConnection: Bool = false) {
    guard let currentEpisode else { return }
    resumeAfterInterruption = false
    errorMessage = nil
    isPlaybackRequested = true
    switch phase {
    case .unloaded:
      startLoading(currentEpisode, waitsForConnection: waitsForConnection)
    case .loading, .seeking:
      if phase == .loading, activeLocalURL != nil {
        engine.prepareSessionInParallel()
      }
      refreshTransport()
    case .ready:
      startReadyItem()
    }
  }

  private func startLoading(
    _ episode: Episode, useDownload: Bool = true, waitsForConnection: Bool = false
  ) {
    let token = beginOperation()
    phase = .loading
    let downloaded = useDownload ? localFile(episode) : nil
    let stream: PodcastAudioEngine.Source =
      episode.keepsStream
      ? .keptStream(
        episode.audioURL, listedType: episode.audioMediaType, waits: waitsForConnection)
      : .media(episode.audioURL)
    let streamEdition = episode.streamEdition
    activeLocalURL = downloaded
    loadedEdition = downloaded != nil ? episode.mediaEdition : streamEdition
    if downloaded != nil { engine.prepareSessionInParallel() }
    let engine = self.engine
    let initialGain = gain
    refreshTransport()
    operation = Task { [weak self] in
      do {
        if let downloaded {
          do {
            try await engine.load(.media(downloaded), gain: initialGain)
          } catch {
            try Task.checkCancellation()
            guard let self, self.generation == token else { return }
            // An unreadable download falls back to the publisher's stream.
            engine.unload()
            engine.releaseSession()
            self.invalidateDownload(episode, downloaded)
            self.activeLocalURL = nil
            self.loadedEdition = streamEdition
            try await engine.load(stream, gain: initialGain)
          }
        } else {
          try await engine.load(stream, gain: initialGain)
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
    loadedAsset = engine.asset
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
        // An interruption, such as a call, pauses playback and cancels the audio session's
        // start. Playing again starts it then.
        guard self.isPlaybackRequested else {
          self.completeOperation()
          self.refreshTransport()
          return
        }
        self.fail(
          String(localized: "The audio output couldn’t be started. Try playing the episode again."))
      }
    }
  }

  /// Moves the loaded media to a time. Playback carries on through the move, so the Lock
  /// Screen and CarPlay keep showing it playing. While playing, the periodic save records
  /// the new place; while paused, it's saved once the media gets there.
  private func seekLoadedItem(to target: Double) {
    let token = beginOperation()
    phase = .seeking
    requestedPosition = target
    let engine = self.engine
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
        if !self.isPlaybackRequested { self.persistPosition() }
      } else {
        self.errorMessage = String(localized: "Couldn’t move to that position. Try seeking again.")
      }
      self.startReadyItem()
    }
  }

  /// Starts a cancellable media operation. A newer operation or a 30 second timeout
  /// invalidates it, so a late result can't change the current episode. While there's no
  /// connection to a stream that started to load, it waits for one, as playback does.
  private func beginOperation() -> UUID {
    operation?.cancel()
    deadline?.cancel()
    let token = UUID()
    generation = token
    deadline = Task { [weak self] in
      while true {
        try? await Task.sleep(for: .seconds(30))
        guard !Task.isCancelled, let self, self.generation == token else { return }
        if self.isWaitingForConnection { continue }
        self.timedOut()
        return
      }
    }
    return token
  }

  /// A media operation or a wait that takes too long fails while you're waiting to play.
  /// After a pause nothing waits on it: the media unloads, keeping its place and any skip on
  /// the way, and loads again when you play.
  private func timedOut() {
    guard !isPlaybackRequested else {
      fail(
        String(
          localized: "The episode took too long to respond. Check your connection and try again."))
      return
    }
    unloadKeepingPlace()
  }

  /// Unloads the media, to load again when you play, keeping its place and any skip on the way.
  private func unloadKeepingPlace() {
    if phase == .ready { checkpoint() }
    stopMediaKeepingRequest()
    engine.releaseSession()
    refreshTransport()
  }

  /// Lets go of the downloaded file of an episode that isn't playing, so it can be removed. The
  /// episode keeps its place, and streams when you play it again.
  func releaseDownload(where isRemoved: (Episode) -> Bool) {
    guard activeLocalURL != nil, !isPlaybackRequested, let currentEpisode, isRemoved(currentEpisode)
    else { return }
    unloadKeepingPlace()
  }

  /// Unloads the media, and keeps where it was asked to go for when it loads again.
  private func stopMediaKeepingRequest() {
    let requested = (requestedPosition, requestedEdition)
    stopMedia()
    (requestedPosition, requestedEdition) = requested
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
    preloader.load(nil)
    isPlaybackRequested = false
    requestedPosition = nil
    requestedEdition = nil
    phase = .unloaded
    engine.unload()
    activeLocalURL = nil
    loadedEdition = nil
    loadedAsset = nil
    isPlaying = false
    clearBuffering()
    resetGainProbe()
  }

  private func fail(_ message: String) {
    unloadKeepingPlace()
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
      if ContinuousClock.now - lastCheckpoint >= Self.checkpointInterval {
        persistProgress()
        preloadNext()
      }
    case .transport:
      refreshTransport()
    case .finished:
      // Media that keeps playing during a seek can reach its end before a move back lands.
      let reachedEnd = phase == .ready || (phase == .seeking && position >= duration)
      guard reachedEnd, let episode = currentEpisode else { return }
      if let measured = Self.validDuration(duration) { episode.measuredDuration = measured }
      episode.finish(at: .now)
      moveOn()
      removeStreams(of: [episode])
    case .failed:
      guard phase == .ready || phase == .seeking else { return }
      if let episode = currentEpisode, activeLocalURL != nil || engine.playsKeptStream {
        let file = activeLocalURL
        if let file { invalidateDownload(episode, file) }
        if isPlaybackRequested {
          checkpoint()
          stopMediaKeepingRequest()
          isPlaybackRequested = true
          errorMessage = nil
          startLoading(episode, useDownload: false)
          return
        }
        if file == nil {
          unloadKeepingPlace()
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
    let playing =
      isPlaybackRequested && (phase == .ready || phase == .seeking) && engine.isPlaying
    if playing != isPlaying { isPlaying = playing }
    // Playing an episode again brings it back to listening history and Continue Playing.
    if playing, let currentEpisode, currentEpisode.isHiddenFromHistory {
      currentEpisode.isHiddenFromHistory = false
    }
    if playing, let currentEpisode, currentEpisode.isRemovedFromContinuePlaying {
      currentEpisode.isRemovedFromContinuePlaying = false
    }
    if isPlaybackRequested && !isPlaying {
      if !isBuffering, bufferingDelay == nil {
        // Brief transitions don't flash a spinner.
        bufferingDelay = Task { [weak self] in
          try? await Task.sleep(for: .milliseconds(250))
          guard !Task.isCancelled, let self else { return }
          self.bufferingDelay = nil
          self.isBuffering = self.isPlaybackRequested && !self.isPlaying
          self.refreshWaitDeadlines()
        }
      }
    } else {
      clearBuffering()
    }
    if streamTrouble != engine.streamTrouble { streamTrouble = engine.streamTrouble }
    refreshWaitDeadlines()
    gainProbe.playbackChanged(isPlaying: isPlaying)
    refreshGainAvailability()
    publishNowPlaying()
  }

  private func clearBuffering() {
    bufferingDelay?.cancel()
    bufferingDelay = nil
    if isBuffering { isBuffering = false }
    refreshWaitDeadlines()
  }

  /// Stops, to be tried again, if playback still waits after a long while, or a shorter one if
  /// the publisher answers with errors once playback reached the end of what's loaded.
  private func refreshWaitDeadlines() {
    refresh(\.patienceDeadline, after: patience, while: isBuffering) { $0.timedOut() }
    let isRefused = isBuffering && phase == .ready && streamTrouble == .publisher
    refresh(\.publisherDeadline, after: publisherPatience, while: isRefused) {
      $0.fail(String(localized: "The publisher’s server isn’t responding. Try again in a moment."))
    }
  }

  /// Has a deadline run while it applies, from when it first did.
  private func refresh(
    _ deadline: ReferenceWritableKeyPath<PlaybackController, Task<Void, Never>?>,
    after duration: Duration, while applies: Bool,
    stop: @escaping @MainActor (PlaybackController) -> Void
  ) {
    guard applies else {
      self[keyPath: deadline]?.cancel()
      self[keyPath: deadline] = nil
      return
    }
    guard self[keyPath: deadline] == nil else { return }
    self[keyPath: deadline] = Task { [weak self] in
      try? await Task.sleep(for: duration)
      guard !Task.isCancelled, let self else { return }
      stop(self)
    }
  }

  private func publishNowPlaying() {
    system.update(position: position, duration: duration, rate: rate, playing: isPlaying)
  }

  /// Shows the selected episode's details as they are now, so the Lock Screen and CarPlay
  /// follow a title or artwork the publisher edits.
  private func followEpisodeDetails() {
    let details = Observations { [weak self] in self?.currentEpisode?.metadata }
    episodeDetails = Task { [weak self] in
      for await metadata in details {
        guard let self, !Task.isCancelled else { return }
        if let metadata, self.system.setEpisode(metadata) { self.publishNowPlaying() }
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
