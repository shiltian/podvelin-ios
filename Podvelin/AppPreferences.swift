import Foundation
import Observation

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
    case migratedLibraryPreferences, migratedPlaybackPreferences
  }

  private let defaults: UserDefaults
  private(set) var values = Values()

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    reload()
  }

  func reload() {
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

  func setAutomaticDownloads(_ policy: AutomaticDownloadPolicy) {
    guard values.downloads.automatic.policy != policy else { return }
    defaults.set(policy.rawValue, forKey: Key.automaticDownloads.rawValue)
    values.downloads.automatic = AutomaticDownloadRule(
      policy: policy, enabledAt: activationDate(for: policy))
  }

  func setRemovePlayedDownloads(_ enabled: Bool) {
    guard values.downloads.removePlayed != enabled else { return }
    defaults.set(enabled, forKey: Key.removePlayedDownloads.rawValue)
    values.downloads.removePlayed = enabled
  }

  func setPlaybackRate(_ rate: Double) {
    defaults.set(rate, forKey: Key.playbackSpeed.rawValue)
    values.playbackRate = rate
  }

  func setPlaybackGain(_ gain: Double) {
    defaults.set(gain, forKey: Key.playbackGain.rawValue)
    values.playbackGain = gain
  }

  func setShowOrders(_ orders: ShowOrders) {
    if orders.display != values.showOrders.display {
      defaults.set(orders.display?.rawValue ?? "showType", forKey: Key.showDisplayOrder.rawValue)
    }
    if orders.playback != values.showOrders.playback {
      defaults.set(orders.playback?.rawValue ?? "showType", forKey: Key.showPlaybackOrder.rawValue)
    }
    if orders != values.showOrders { values.showOrders = orders }
  }

  func setPlaylistOrders(_ orders: EpisodeOrders) {
    if orders.display != values.playlistOrders.display {
      defaults.set(orders.display.rawValue, forKey: Key.playlistDisplayOrder.rawValue)
    }
    if orders.playback != values.playlistOrders.playback {
      defaults.set(orders.playback.rawValue, forKey: Key.playlistPlaybackOrder.rawValue)
    }
    if orders != values.playlistOrders { values.playlistOrders = orders }
  }

  func migrateLibrary(
    downloads: DownloadDefaults?, showOrders: EpisodeOrders?, playlistOrders: EpisodeOrders
  ) {
    guard !defaults.bool(forKey: Key.migratedLibraryPreferences.rawValue) else { return }
    if let downloads {
      if downloads.automatic.policy == .allNew,
        defaults.object(forKey: Key.automaticDownloads.rawValue) == nil
      {
        defaults.set(downloads.automatic.enabledAt, forKey: Key.allNewDownloadsSince.rawValue)
      }
      importValue(downloads.automatic.policy.rawValue, for: .automaticDownloads)
      importValue(downloads.removePlayed, for: .removePlayedDownloads)
    }
    if let showOrders {
      importValue(showOrders.display.rawValue, for: .showDisplayOrder)
      importValue(showOrders.playback.rawValue, for: .showPlaybackOrder)
    }
    importValue(playlistOrders.display.rawValue, for: .playlistDisplayOrder)
    importValue(playlistOrders.playback.rawValue, for: .playlistPlaybackOrder)
    defaults.set(true, forKey: Key.migratedLibraryPreferences.rawValue)
    reload()
  }

  func migratePlayback(rate: Double, gain: Double) {
    guard !defaults.bool(forKey: Key.migratedPlaybackPreferences.rawValue) else { return }
    importValue(PlaybackController.boundedRate(rate), for: .playbackSpeed)
    importValue(PlaybackController.boundedGain(gain), for: .playbackGain)
    defaults.set(true, forKey: Key.migratedPlaybackPreferences.rawValue)
    reload()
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

  private func importValue(_ value: Any, for key: Key) {
    if defaults.object(forKey: key.rawValue) == nil { defaults.set(value, forKey: key.rawValue) }
  }
}
