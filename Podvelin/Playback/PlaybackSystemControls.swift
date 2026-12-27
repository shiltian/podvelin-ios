import AVFoundation
import MediaPlayer
import UIKit

@MainActor
final class PlaybackSystemControls {
  enum Event: Sendable {
    case play
    case pause
    case toggle
    case seek(Double)
    case skip(Double)
    case rate(Double)
    case routeChanged(removed: Bool)
    case sessionDeactivated(interrupted: Bool)
    case considerResuming(Bool)
    case mediaReset
  }

  /// What Now Playing shows of an episode.
  private struct Details: Equatable {
    let id: String
    let title: String
    let show: String
    let artworkURL: URL?
    let isVideo: Bool

    init(_ episode: PodcastEpisode) {
      id = episode.id
      title = episode.title
      show = episode.showTitle
      artworkURL = episode.effectiveArtworkURL
      isVideo = episode.isVideo
    }
  }

  static let rates: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3]
  nonisolated static let rewindInterval: Double = 15
  nonisolated static let forwardInterval: Double = 30

  var onEvent: ((Event) -> Void)?
  private let commands = MPRemoteCommandCenter.shared()
  private let nowPlaying = MPNowPlayingInfoCenter.default()
  private var targets: [(MPRemoteCommand, Any)] = []
  private var sessionObservers: [NotificationCenter.ObservationToken] = []
  private var notifications: [NSObjectProtocol] = []
  private var artworkTask: Task<Void, Never>?
  private var details: Details?
  private var info: [String: Any] = [:]

  init() {
    registerCommands()
    observeSession()
  }

  isolated deinit {
    artworkTask?.cancel()
    for (command, token) in targets { command.removeTarget(token) }
    for token in notifications { NotificationCenter.default.removeObserver(token) }
  }

  /// Shows an episode's details and returns whether they changed. The same episode keeps
  /// its timing, so details a publisher edits can be shown while it plays.
  @discardableResult
  func setEpisode(_ episode: PodcastEpisode) -> Bool {
    let updated = Details(episode)
    guard updated != details else { return false }
    let previous = details
    details = updated
    let artwork = info[MPMediaItemPropertyArtwork]
    if previous?.id != updated.id { info.removeAll() }
    info[MPMediaItemPropertyTitle] = updated.title
    // The show appears once; CarPlay and the Lock Screen would repeat an album title too.
    info[MPMediaItemPropertyArtist] = updated.show
    info[MPNowPlayingInfoPropertyExternalContentIdentifier] = updated.id
    info[MPNowPlayingInfoPropertyMediaType] =
      updated.isVideo
      ? MPNowPlayingInfoMediaType.video.rawValue : MPNowPlayingInfoMediaType.audio.rawValue
    info[MPMediaItemPropertyArtwork] = artwork
    if previous?.artworkURL != updated.artworkURL { showArtwork(at: updated.artworkURL) }
    setCommandsEnabled(true)
    return true
  }

  /// Shows artwork made at the size the player shows it, at once if it's in memory. Until other
  /// artwork loads, the artwork shown stays, so Now Playing doesn't show its placeholder in
  /// between.
  private func showArtwork(at url: URL?) {
    artworkTask?.cancel()
    guard let url else {
      info[MPMediaItemPropertyArtwork] = nil
      return
    }
    let request = ArtworkStore.Request(
      url: url, maximumPixels: ArtworkStore.Request.largestPixelSize)
    if let made = ArtworkStore.shared.cachedArtwork(for: request) {
      info[MPMediaItemPropertyArtwork] = Self.mediaArtwork(made.image)
      return
    }
    artworkTask = Task { [weak self] in
      let made = await ArtworkStore.shared.artwork(for: request)
      guard let self, !Task.isCancelled else { return }
      // Artwork that can't be loaded isn't shown, nor the artwork it replaces.
      self.info[MPMediaItemPropertyArtwork] = made.map { Self.mediaArtwork($0.image) }
      self.nowPlaying.nowPlayingInfo = self.info
    }
  }

  private static func mediaArtwork(_ image: CGImage) -> MPMediaItemArtwork {
    let image = UIImage(cgImage: image)
    // MediaPlayer requests this immutable image from its own queue.
    return MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
  }

  func update(position: Double, duration: Double, rate: Double, playing: Bool) {
    guard !info.isEmpty else { return }
    info[MPMediaItemPropertyPlaybackDuration] = duration > 0 ? duration : nil
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
    info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? rate : 0
    info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = rate
    commands.changePlaybackPositionCommand.isEnabled = duration > 0
    nowPlaying.nowPlayingInfo = info
  }

  func clear() {
    artworkTask?.cancel()
    artworkTask = nil
    details = nil
    guard !info.isEmpty else { return }
    info.removeAll()
    nowPlaying.nowPlayingInfo = nil
    setCommandsEnabled(false)
  }

  private func registerCommands() {
    register(commands.playCommand) { _ in .play }
    register(commands.pauseCommand) { _ in .pause }
    register(commands.togglePlayPauseCommand) { _ in .toggle }
    commands.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.rewindInterval)]
    commands.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.forwardInterval)]
    commands.changePlaybackRateCommand.supportedPlaybackRates = Self.rates.map(
      NSNumber.init(value:))
    register(commands.skipBackwardCommand) { event in
      (event as? MPSkipIntervalCommandEvent).map { .skip(-$0.interval) }
    }
    register(commands.skipForwardCommand) { event in
      (event as? MPSkipIntervalCommandEvent).map { .skip($0.interval) }
    }
    // Headphones and cars send these when you press for another track. They skip within the
    // episode, as the buttons on screen do.
    register(commands.previousTrackCommand) { _ in .skip(-Self.rewindInterval) }
    register(commands.nextTrackCommand) { _ in .skip(Self.forwardInterval) }
    register(commands.changePlaybackPositionCommand) { event in
      (event as? MPChangePlaybackPositionCommandEvent).map { .seek($0.positionTime) }
    }
    register(commands.changePlaybackRateCommand) { event in
      (event as? MPChangePlaybackRateCommandEvent).map { .rate(Double($0.playbackRate)) }
    }
    setCommandsEnabled(false)
  }

  private func register(
    _ command: MPRemoteCommand,
    event: @escaping @Sendable (MPRemoteCommandEvent) -> Event?
  ) {
    let token = command.addTarget { @Sendable [weak self] commandEvent in
      guard let event = event(commandEvent) else { return .commandFailed }
      Task { @MainActor [weak self] in self?.onEvent?(event) }
      return .success
    }
    targets.append((command, token))
  }

  private func setCommandsEnabled(_ enabled: Bool) {
    for (command, _) in targets { command.isEnabled = enabled }
  }

  private func observeSession() {
    let center = NotificationCenter.default
    let session = AVAudioSession.sharedInstance()
    sessionObservers = [
      center.addObserver(of: session, for: .didBecomeInactive) { [weak self] message in
        let interrupted: Bool
        switch message.deactivationResult {
        case .systemInterruption: interrupted = true
        case .appDeactivated: interrupted = false
        @unknown default: interrupted = true
        }
        self?.onEvent?(.sessionDeactivated(interrupted: interrupted))
      },
      center.addObserver(of: session, for: .resumptionRecommendation) { [weak self] message in
        self?.onEvent?(.considerResuming(message.recommendation == .shouldResume))
      },
    ]
    notifications = [
      center.addObserver(
        forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
      ) {
        [weak self] notification in
        let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let removed = reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
        MainActor.assumeIsolated { self?.onEvent?(.routeChanged(removed: removed)) }
      },
      center.addObserver(
        forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main
      ) {
        [weak self] _ in
        MainActor.assumeIsolated { self?.onEvent?(.mediaReset) }
      },
    ]
  }

}
