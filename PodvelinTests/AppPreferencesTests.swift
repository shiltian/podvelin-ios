import Foundation
import Testing
import UIKit

@testable import Podvelin

@MainActor
struct AppPreferencesTests {
  private func isolatedDefaults() -> UserDefaults {
    let name = "PodvelinTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
  }

  /// Its own notifications, so becoming active doesn't reach the stores other tests use.
  private let notifications = NotificationCenter()

  private func becomeActive() {
    notifications.post(name: UIApplication.didBecomeActiveNotification, object: nil)
  }

  @Test func appliesChangesMadeInSettingsWhenTheAppBecomesActive() {
    let defaults = isolatedDefaults()
    let preferences = AppPreferences(defaults: defaults, notifications: notifications)
    #expect(preferences.values.playbackRate == 1)

    // Settings → Apps → Podvelin writes the same keys.
    defaults.set(1.5, forKey: "playbackSpeed")
    defaults.set("lastWeek", forKey: "automaticDownloads")
    defaults.set("oldest", forKey: "showPlaybackOrder")
    defaults.set(false, forKey: "downloadWhenSaving")
    becomeActive()

    #expect(preferences.values.playbackRate == 1.5)
    #expect(preferences.values.downloads.automatic.policy == .lastWeek)
    #expect(preferences.values.showOrders.playback == .oldest)
    #expect(!preferences.values.downloadsWhenSaving)
  }

  /// Settings → Apps → Podvelin shows the defaults the app uses.
  @Test func settingsShowTheAppsDefaults() throws {
    let url = try #require(
      Bundle.main.url(
        forResource: "Root", withExtension: "plist",
        subdirectory: "Settings.bundle"))
    let root = try #require(NSDictionary(contentsOf: url) as? [String: Any])
    let specifiers = try #require(root["PreferenceSpecifiers"] as? [[String: Any]])
    let shown = Dictionary(
      uniqueKeysWithValues: specifiers.compactMap { specifier in
        (specifier["Key"] as? String).flatMap { key in
          specifier["DefaultValue"].map { (key, "\($0)") }
        }
      })
    let standard = AppPreferences.Values()
    #expect(shown["automaticDownloads"] == standard.downloads.automatic.policy.rawValue)
    #expect(shown["removePlayedDownloads"] == "\(standard.downloads.removePlayed ? 1 : 0)")
    #expect(Double(shown["playbackSpeed"] ?? "") == standard.playbackRate)
    #expect(Double(shown["playbackGain"] ?? "") == standard.playbackGain)
    #expect(shown["showDisplayOrder"] == "showType" && standard.showOrders.display == nil)
    #expect(shown["showPlaybackOrder"] == "showType" && standard.showOrders.playback == nil)
    #expect(shown["playlistDisplayOrder"] == standard.playlistOrders.display.rawValue)
    #expect(shown["playlistPlaybackOrder"] == standard.playlistOrders.playback.rawValue)
    #expect(shown["automaticTranscripts"] == "\(standard.transcribesAutomatically ? 1 : 0)")
    #expect(shown["downloadWhenSaving"] == "\(standard.downloadsWhenSaving ? 1 : 0)")
  }

  @Test func boundsValuesOutsideTheSupportedRange() {
    let defaults = isolatedDefaults()
    defaults.set(9.0, forKey: "playbackSpeed")
    defaults.set(-40.0, forKey: "playbackGain")
    let preferences = AppPreferences(defaults: defaults)
    #expect(preferences.values.playbackRate == 3)
    #expect(preferences.values.playbackGain == PlaybackController.gainRange.lowerBound)
  }
}
