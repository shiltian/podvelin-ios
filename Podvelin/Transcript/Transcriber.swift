import AVFoundation
import Network
import OSLog
import Observation
import UIKit

/// Makes transcripts on this iPhone, one at a time: of the episode that plays, a little ahead
/// of it, and of episodes you ask for.
@MainActor
@Observable
final class Transcriber {
  /// An episode's audio to transcribe.
  struct Job: Equatable, Sendable {
    let episodeID: PodcastEpisode.ID
    let edition: TranscriptMediaEdition
    let audio: AVURLAsset
    /// The language the feed gives, or the one you chose.
    let language: String
    /// Whether you asked for it, rather than it being made as the episode plays.
    let isRequested: Bool
  }

  struct Failure: Equatable {
    let episodeID: PodcastEpisode.ID
    let message: String
    private let id = UUID()
  }

  private static let log = Logger(category: "Transcriber")
  /// How often it looks whether there's more to make.
  private static let pause: Duration = .seconds(5)
  private static let attempts = 3
  private static let retryDelay: Duration = .seconds(2)
  /// Passages are found faster than they can be read.
  private static let displayInterval: Duration = .milliseconds(250)

  private let playback: PlaybackController
  private let library: Library
  private let store: TranscriptStore
  private let network = NWPathMonitor()

  /// What's being transcribed, or was last and has nothing after it.
  private(set) var job: Job?
  /// The last transcript you asked for that couldn't be made.
  private(set) var failure: Failure?
  private var transcript: DeviceTranscript?
  private var isWorking = false
  private var requested: Job?
  private var isRequestDone = false
  /// Episodes whose transcripts you stopped or deleted, which aren't made on their own again
  /// until the next launch.
  private var declined: Set<PodcastEpisode.ID> = []
  @ObservationIgnored private var work: Task<Void, Never>?
  @ObservationIgnored private var updates: Task<Void, Never>?

  init(playback: PlaybackController, library: Library, store: TranscriptStore = .shared) {
    self.playback = playback
    self.library = library
    self.store = store
    guard DeviceTranscriptGenerator.isAvailable else { return }
    network.start(queue: .main)
    UIDevice.current.isBatteryMonitoringEnabled = true
    let jobs = Observations { [weak self] in self?.wanted }
    updates = Task { [weak self] in
      for await job in jobs {
        guard let self, !Task.isCancelled else { return }
        self.begin(job)
      }
    }
  }

  isolated deinit {
    updates?.cancel()
    work?.cancel()
    network.cancel()
  }

  /// The transcript being made of an episode's audio, which has no passages at first.
  func transcript(
    of episodeID: PodcastEpisode.ID, in edition: TranscriptMediaEdition
  ) -> DeviceTranscript? {
    guard let job, job.episodeID == episodeID, job.edition == edition, let transcript,
      isWorking || !transcript.passages.isEmpty
    else { return nil }
    return transcript
  }

  /// Transcribes a whole episode, before any that play.
  func request(_ job: Job) {
    declined.remove(job.episodeID)
    isRequestDone = false
    requested = job
    begin(wanted)
  }

  /// Stops transcribing an episode. What's made of it stays.
  func stop(_ episodeID: PodcastEpisode.ID) {
    declined.insert(episodeID)
    if requested?.episodeID == episodeID { requested = nil }
    begin(wanted)
  }

  func removeTranscript(of episodeID: PodcastEpisode.ID) async throws {
    stop(episodeID)
    try await store.removeDeviceCopy(for: episodeID)
  }

  // MARK: Choosing what to transcribe

  private var wanted: Job? {
    // A stream can be read only while the player has it loaded.
    let requested = requested.flatMap { job in
      job.audio.url.isFileURL || job.audio === playback.loadedAsset ? job : nil
    }
    return isRequestDone ? automatic ?? requested : requested ?? automatic
  }

  /// The episode that plays, when its publisher has no transcript. It's transcribed from when
  /// it first plays until the player is done with it.
  private var automatic: Job? {
    guard let episode = playback.currentEpisode, let audio = playback.loadedAsset,
      let edition = playback.loadedEdition, let show = episode.show, let language = show.language,
      playback.isPlaying || job?.episodeID == episode.id,
      library.transcribesAutomatically(show), !declined.contains(episode.id),
      TranscriptStore.preferredSources(from: episode.transcriptSources).isEmpty,
      DeviceTranscriptGenerator.canTranscribe(audio.url)
    else { return nil }
    return Job(
      episodeID: episode.id, edition: edition, audio: audio, language: language,
      isRequested: false)
  }

  /// Whether now is a good time to transcribe what you didn't ask for.
  private func mayWork(on job: Job) -> Bool {
    if job.isRequested { return true }
    let system = ProcessInfo.processInfo
    return !system.isLowPowerModeEnabled
      && [.nominal, .fair].contains(system.thermalState)
      && (job.audio.url.isFileURL || !network.currentPath.isConstrained)
  }

  /// Whether to transcribe the whole episode, rather than as it plays. Doing that for a stream
  /// loads all of it, which may never be played.
  private func makesAll(of job: Job) -> Bool {
    job.isRequested || job.audio.url.isFileURL
      || ([.charging, .full].contains(UIDevice.current.batteryState) && hasFreeNetwork)
  }

  private var hasFreeNetwork: Bool {
    !network.currentPath.isExpensive && !network.currentPath.isConstrained
  }

  // MARK: Transcribing

  private func begin(_ next: Job?) {
    guard next != job else { return }
    work?.cancel()
    if next?.episodeID != job?.episodeID || next?.edition != job?.edition { transcript = nil }
    if next != nil { failure = nil }
    isWorking = false
    job = next
    work = next.map { job in
      Task { await perform(job) }
    }
  }

  private func perform(_ job: Job) async {
    do {
      try await transcribe(job)
      try Task.checkCancellation()
      if job.isRequested { isRequestDone = true }
    } catch {
      guard !Task.isCancelled else { return }
      Self.log.error("Could not transcribe an episode: \(error.localizedDescription)")
      if job.isRequested {
        failure = Failure(episodeID: job.episodeID, message: error.localizedDescription)
        requested = nil
      }
    }
    isWorking = false
  }

  private func transcribe(_ job: Job) async throws {
    guard let duration = try? await job.audio.load(.duration).seconds, duration.isFinite,
      duration > 0
    else { throw DeviceTranscriptError.cannotReadAudio }
    var saved = await store.deviceTranscript(
      of: job.episodeID, in: job.edition, lasting: duration)
    // One you started in a language you chose goes on in it.
    let language = job.isRequested ? job.language : saved?.language ?? job.language
    guard let locale = await DeviceTranscriptGenerator.locale(for: language) else {
      throw DeviceTranscriptError.unsupportedLanguage
    }
    if saved?.language != locale.identifier { saved = nil }
    try Task.checkCancellation()
    var transcript =
      saved
      ?? DeviceTranscript(edition: job.edition, language: locale.identifier, duration: duration)
    self.transcript = transcript
    guard !transcript.isComplete else { return }

    isWorking = job.isRequested
    guard
      try await DeviceTranscriptGenerator.prepareModel(
        for: locale, mayDownload: job.isRequested || hasFreeNetwork)
    else { throw DeviceTranscriptError.modelUnavailable }
    try Task.checkCancellation()

    var failures = 0
    while !transcript.isComplete {
      let position =
        playback.isCurrent(job.episodeID, playing: job.edition) ? playback.position : 0
      guard mayWork(on: job),
        let part = transcript.nextPart(from: position, all: makesAll(of: job))
      else {
        isWorking = false
        try await Task.sleep(for: Self.pause)
        continue
      }
      isWorking = true
      let made = transcript.made
      do {
        try await make(part, of: &transcript, from: job.audio, locale: locale)
        failures = 0
      } catch {
        // Reading fails when the app is suspended, and goes on from there afterwards.
        try Task.checkCancellation()
        failures = transcript.made == made ? failures + 1 : 1
        if failures == Self.attempts { throw error }
        try await Task.sleep(for: Self.retryDelay)
      }
      guard transcript.made != made else { continue }
      self.transcript = transcript
      try await store.save(transcript, of: job.episodeID)
      try Task.checkCancellation()
    }
  }

  private func make(
    _ part: DeviceTranscript.Part, of transcript: inout DeviceTranscript, from audio: AVURLAsset,
    locale: Locale
  ) async throws {
    var end = part.upperBound
    var displayed = ContinuousClock.now
    let passages = DeviceTranscriptGenerator.passages(
      // The duration can be an estimate, so the last part goes on to where the audio ends.
      in: CMTimeRange(
        start: CMTime(seconds: part.lowerBound, preferredTimescale: 1_000),
        end: end < transcript.duration
          ? CMTime(seconds: end, preferredTimescale: 1_000) : .positiveInfinity),
      of: audio, locale: locale)
    for try await passage in passages {
      try Task.checkCancellation()
      if let start = passage.start, transcript.cutsOff(passage, atEndOf: part) {
        end = start
        break
      }
      transcript.add(passage, foundIn: part)
      if ContinuousClock.now - displayed >= Self.displayInterval {
        self.transcript = transcript
        displayed = .now
      }
    }
    // The passages also end when this is cancelled.
    try Task.checkCancellation()
    transcript.finish(part, at: end)
  }
}
