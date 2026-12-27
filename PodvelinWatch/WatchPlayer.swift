import AVFoundation
import MediaPlayer
import OSLog
import Observation
import UIKit

/// Plays an episode's file on the watch, to headphones, also while another app such as Workout
/// is in front.
@MainActor
@Observable
final class WatchPlayer {
  struct Progress {
    let listening: WatchListening
    /// Whether playback stopped there, rather than going on.
    let isSettled: Bool
  }

  static let rewindInterval = 15.0
  static let forwardInterval = 30.0
  private static let recordInterval: Duration = .seconds(10)
  private static let log = Logger(category: "Player")

  private(set) var episode: WatchEpisode?
  private(set) var isPlaybackRequested = false
  private(set) var position = 0.0
  private(set) var duration = 0.0
  private(set) var errorMessage: String?

  var fractionPlayed: Double { duration > 0 ? min(1, position / duration) : 0 }

  @ObservationIgnored var onProgress: ((Progress) -> Void)?
  @ObservationIgnored var onFinish: ((WatchEpisode) -> Void)?
  @ObservationIgnored private let player = AVPlayer()
  @ObservationIgnored private var starting: Task<Void, Never>?
  @ObservationIgnored private var artwork: MPMediaItemArtwork?
  @ObservationIgnored private var lastRecord = ContinuousClock.now
  @ObservationIgnored private var resumesAfterInterruption = false
  @ObservationIgnored private var sessionObservers: [NotificationCenter.ObservationToken] = []

  init() {
    registerCommands()
    observePlayback()
  }

  /// Plays an episode's file or stream from where you are in it.
  func play(_ episode: WatchEpisode, from media: URL) {
    if self.episode != nil { pause() }
    self.episode = episode
    position = episode.position
    duration = episode.duration ?? 0
    showArtwork(of: episode)
    let item = AVPlayerItem(url: media)
    item.audioTimePitchAlgorithm = .timeDomain
    player.replaceCurrentItem(with: item)
    if position > 0 { move(to: position) }
    play()
  }

  func play() {
    guard let episode else { return }
    errorMessage = nil
    resumesAfterInterruption = false
    isPlaybackRequested = true
    starting?.cancel()
    starting = Task {
      do {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        // Asks for headphones when none are connected.
        let isActive = try await session.activate()
        guard !Task.isCancelled else { return }
        guard isActive else { throw CancellationError() }
        player.defaultRate = Float(episode.rate)
        player.play()
        record(settled: true)
        publish()
      } catch {
        guard !Task.isCancelled else { return }
        Self.log.error("Could not start audio: \(error.localizedDescription)")
        isPlaybackRequested = false
        errorMessage = String(localized: "Connect headphones to listen.")
        publish()
      }
    }
  }

  func pause() {
    starting?.cancel()
    resumesAfterInterruption = false
    guard isPlaybackRequested else { return }
    isPlaybackRequested = false
    player.pause()
    record(settled: true)
    publish()
  }

  /// Lets go of the episode, without a record of where it was.
  func stop() {
    starting?.cancel()
    player.pause()
    clear()
    publish()
  }

  func dismissError() { errorMessage = nil }

  func skip(by interval: Double) { seek(to: position + interval) }

  func seek(to seconds: Double) {
    guard episode != nil else { return }
    position = max(0, duration > 0 ? min(seconds, duration) : seconds)
    move(to: position)
    record(settled: !isPlaybackRequested)
    publish()
  }

  private func move(to seconds: Double) {
    player.seek(
      to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero,
      toleranceAfter: .zero)
  }

  private func record(settled: Bool, finished: Bool = false) {
    guard let episode else { return }
    lastRecord = .now
    onProgress?(
      Progress(
        listening: WatchListening(
          episodeID: episode.id, position: finished ? 0 : position,
          duration: duration > 0 ? duration : nil, isFinished: finished, date: .now),
        isSettled: settled))
  }

  // MARK: Following the player

  private func observePlayback() {
    player.addPeriodicTimeObserver(
      forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main
    ) { [weak self] time in
      MainActor.assumeIsolated { self?.moved(to: time.seconds) }
    }
    let center = NotificationCenter.default
    center.addObserver(
      forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.finished() }
    }
    center.addObserver(
      forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.failed() }
    }
    let session = AVAudioSession.sharedInstance()
    sessionObservers = [
      center.addObserver(of: session, for: .didBecomeInactive) { [weak self] message in
        if case .appDeactivated = message.deactivationResult { return }
        self?.interrupted()
      },
      center.addObserver(of: session, for: .resumptionRecommendation) { [weak self] message in
        guard let self, resumesAfterInterruption else { return }
        if message.recommendation == .shouldResume { play() }
      },
    ]
    center.addObserver(
      forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
    ) { [weak self] notification in
      let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
      // Headphones that disconnect pause, as they do everywhere.
      guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
      MainActor.assumeIsolated { self?.pause() }
    }
  }

  private func moved(to seconds: Double) {
    guard isPlaybackRequested, player.timeControlStatus == .playing, seconds.isFinite else {
      return
    }
    position = seconds
    if let measured = player.currentItem?.duration.seconds, measured.isFinite, measured > 0,
      measured != duration
    {
      duration = measured
      publish()
    }
    if ContinuousClock.now - lastRecord >= Self.recordInterval { record(settled: false) }
  }

  private func finished() {
    guard let episode else { return }
    record(settled: true, finished: true)
    clear()
    onFinish?(episode)
    publish()
  }

  private func clear() {
    isPlaybackRequested = false
    resumesAfterInterruption = false
    episode = nil
    position = 0
    player.replaceCurrentItem(with: nil)
  }

  private func failed() {
    pause()
    errorMessage = String(localized: "This episode couldn’t be played.")
  }

  private func interrupted() {
    let wasPlaying = isPlaybackRequested
    pause()
    resumesAfterInterruption = wasPlaying
  }

  // MARK: Now Playing

  private func registerCommands() {
    let commands = MPRemoteCommandCenter.shared()
    register(commands.playCommand) { player, _ in player.play() }
    register(commands.pauseCommand) { player, _ in player.pause() }
    register(commands.togglePlayPauseCommand) { player, _ in
      if player.isPlaybackRequested { player.pause() } else { player.play() }
    }
    commands.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.rewindInterval)]
    commands.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.forwardInterval)]
    register(commands.skipBackwardCommand) { player, _ in player.skip(by: -Self.rewindInterval) }
    register(commands.skipForwardCommand) { player, _ in player.skip(by: Self.forwardInterval) }
    register(commands.changePlaybackPositionCommand) { player, time in
      if let time { player.seek(to: time) }
    }
  }

  private func register(
    _ command: MPRemoteCommand,
    action: @escaping @MainActor @Sendable (WatchPlayer, Double?) -> Void
  ) {
    command.addTarget { @Sendable [weak self] event in
      let time = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
      Task { @MainActor in
        if let self { action(self, time) }
      }
      return .success
    }
  }

  private func showArtwork(of episode: WatchEpisode) {
    artwork = nil
    guard let url = episode.artworkURL else { return }
    Task {
      guard let image = await WatchArtwork.shared.image(at: url), self.episode?.id == episode.id
      else { return }
      artwork = Self.mediaArtwork(image)
      publish()
    }
  }

  /// The system asks for the image from a queue of its own.
  private nonisolated static func mediaArtwork(_ image: CGImage) -> MPMediaItemArtwork {
    let image = UIImage(cgImage: image)
    return MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
  }

  private func publish() {
    let center = MPNowPlayingInfoCenter.default()
    guard let episode else {
      center.nowPlayingInfo = nil
      center.playbackState = .stopped
      return
    }
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: episode.title,
      MPMediaItemPropertyArtist: episode.showTitle,
      MPNowPlayingInfoPropertyExternalContentIdentifier: episode.id,
      MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
      MPMediaItemPropertyPlaybackDuration: duration,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
      MPNowPlayingInfoPropertyDefaultPlaybackRate: episode.rate,
      MPNowPlayingInfoPropertyPlaybackRate: isPlaybackRequested ? episode.rate : 0,
    ]
    info[MPMediaItemPropertyArtwork] = artwork
    center.nowPlayingInfo = info
    center.playbackState = isPlaybackRequested ? .playing : .paused
  }
}
