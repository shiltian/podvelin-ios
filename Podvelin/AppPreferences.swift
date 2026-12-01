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

  struct Values: Equatable {
    var downloads = DownloadDefaults()
    var playbackRate: Double = 1
    var playbackGain: Double = 0
    var showOrders = ShowOrders()
    var playlistOrders = EpisodeOrders.manual
  }

  private enum Key: String {
    case automaticDownloads, removePlayedDownloads, allNewDownloadsSince
    case playbackSpeed, playbackGain
    case showDisplayOrder, showPlaybackOrder, playlistDisplayOrder, playlistPlaybackOrder
  }

  private let defaults: UserDefaults
  private(set) var values = Values()
  @ObservationIgnored private var observer: NSObjectProtocol?

  /// Settings → Apps → Podvelin edits these defaults while Podvelin is in the background,
  /// so they are read again whenever the app becomes active.
  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    reload()
    observer = NotificationCenter.default.addObserver(
      forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.reload() }
    }
  }

  isolated deinit {
    if let observer { NotificationCenter.default.removeObserver(observer) }
  }

  private func reload() {
    let policy =
      defaults.string(forKey: Key.automaticDownloads.rawValue)
      .flatMap(AutomaticDownloadPolicy.init(rawValue:)) ?? .off
    let downloadRule = AutomaticDownloadRule(policy: policy, enabledAt: activationDate(for: policy))
    let updated = Values(
      downloads: DownloadDefaults(
        automatic: downloadRule,
        removePlayed: defaults.object(forKey: Key.removePlayedDownloads.rawValue) as? Bool ?? true),
      playbackRate: PlaybackController.boundedRate(
        defaults.object(forKey: Key.playbackSpeed.rawValue) as? Double ?? 1),
      playbackGain: PlaybackController.boundedGain(
        defaults.double(forKey: Key.playbackGain.rawValue)),
      showOrders: ShowOrders(
        display: showOrder(readOrder(.showDisplayOrder)),
        playback: showOrder(readOrder(.showPlaybackOrder))),
      playlistOrders: EpisodeOrders(
        display: readOrder(.playlistDisplayOrder) ?? .manual,
        playback: readOrder(.playlistPlaybackOrder) ?? .manual))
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
