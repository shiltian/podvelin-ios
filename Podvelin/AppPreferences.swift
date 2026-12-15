import Foundation
import Observation
import UIKit

@MainActor
@Observable
final class AppPreferences {
  struct ShowOrders: Codable, Equatable, Sendable {
    var display: EpisodeOrder?
    var playback: EpisodeOrder?

    func resolved(for show: PodcastShow) -> EpisodeOrders {
      resolved(over: show.isSerial ? .serial : .episodic)
    }

    func resolved(over defaults: EpisodeOrders) -> EpisodeOrders {
      EpisodeOrders(
        display: display ?? defaults.display, playback: playback ?? defaults.playback)
    }
  }

  /// The app's settings. A new value holds the defaults, which Settings → Apps → Podvelin
  /// shows too.
  struct Values: Equatable {
    var downloads = DownloadDefaults()
    var playbackRate: Double = 1
    var playbackGain: Double = 0
    var showOrders = ShowOrders()
    var playlistOrders = EpisodeOrders.manual
    var transcribesAutomatically = false
    /// Saving an episode also downloads it, as Apple Podcasts does by default.
    var downloadsWhenSaving = true
  }

  private enum Key: String {
    case automaticDownloads, removePlayedDownloads, allNewDownloadsSince, downloadWhenSaving
    case playbackSpeed, playbackGain
    case showDisplayOrder, showPlaybackOrder, playlistDisplayOrder, playlistPlaybackOrder
    case automaticTranscripts
  }

  private let defaults: UserDefaults
  private let notifications: NotificationCenter
  private(set) var values = Values()
  @ObservationIgnored private var observer: NSObjectProtocol?

  /// Settings → Apps → Podvelin edits these defaults while Podvelin is in the background,
  /// so they are read again whenever the app becomes active, as `notifications` reports.
  init(defaults: UserDefaults = .standard, notifications: NotificationCenter = .default) {
    self.defaults = defaults
    self.notifications = notifications
    reload()
    observer = notifications.addObserver(
      forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.reload() }
    }
  }

  isolated deinit {
    if let observer { notifications.removeObserver(observer) }
  }

  /// Reads the settings, using the default for any that's unset or unreadable.
  private func reload() {
    let standard = Values()
    let policy =
      defaults.string(forKey: Key.automaticDownloads.rawValue)
      .flatMap(AutomaticDownloadPolicy.init(rawValue:)) ?? standard.downloads.automatic.policy
    let downloadRule = AutomaticDownloadRule(policy: policy, enabledAt: activationDate(for: policy))
    let updated = Values(
      downloads: DownloadDefaults(
        automatic: downloadRule,
        removePlayed: defaults.object(forKey: Key.removePlayedDownloads.rawValue) as? Bool
          ?? standard.downloads.removePlayed),
      playbackRate: PlaybackController.boundedRate(
        defaults.object(forKey: Key.playbackSpeed.rawValue) as? Double ?? standard.playbackRate),
      playbackGain: PlaybackController.boundedGain(
        defaults.object(forKey: Key.playbackGain.rawValue) as? Double ?? standard.playbackGain),
      showOrders: ShowOrders(
        display: showOrder(readOrder(.showDisplayOrder)) ?? standard.showOrders.display,
        playback: showOrder(readOrder(.showPlaybackOrder)) ?? standard.showOrders.playback),
      playlistOrders: EpisodeOrders(
        display: readOrder(.playlistDisplayOrder) ?? standard.playlistOrders.display,
        playback: readOrder(.playlistPlaybackOrder) ?? standard.playlistOrders.playback),
      transcribesAutomatically: defaults.object(forKey: Key.automaticTranscripts.rawValue) as? Bool
        ?? standard.transcribesAutomatically,
      downloadsWhenSaving: defaults.object(forKey: Key.downloadWhenSaving.rawValue) as? Bool
        ?? standard.downloadsWhenSaving)
    if updated != values { values = updated }
  }

  func setPlaybackRate(_ rate: Double) {
    defaults.set(rate, forKey: Key.playbackSpeed.rawValue)
    values.playbackRate = rate
  }

  private func activationDate(for policy: AutomaticDownloadPolicy) -> Date {
    let key = Key.allNewDownloadsSince.rawValue
    let previous = defaults.object(forKey: key) as? Date
    guard policy == .allNew else {
      if previous != nil { defaults.removeObject(forKey: key) }
      return .distantPast
    }
    if let previous { return previous }
    let date = Date.now
    defaults.set(date, forKey: key)
    return date
  }

  private func readOrder(_ key: Key) -> EpisodeOrder? {
    defaults.string(forKey: key.rawValue).flatMap(EpisodeOrder.init(rawValue:))
  }

  private func showOrder(_ order: EpisodeOrder?) -> EpisodeOrder? {
    order == .manual ? nil : order
  }
}
