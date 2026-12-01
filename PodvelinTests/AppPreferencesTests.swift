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

  private func becomeActive() {
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
  }

  @Test func appliesChangesMadeInSettingsWhenTheAppBecomesActive() {
    let defaults = isolatedDefaults()
    let preferences = AppPreferences(defaults: defaults)
    #expect(preferences.values.playbackRate == 1)

    // Settings → Apps → Podvelin writes the same keys.
    defaults.set(1.5, forKey: "playbackSpeed")
    defaults.set("lastWeek", forKey: "automaticDownloads")
    defaults.set("oldest", forKey: "showPlaybackOrder")
    becomeActive()

    #expect(preferences.values.playbackRate == 1.5)
    #expect(preferences.values.downloads.automatic.policy == .lastWeek)
    #expect(preferences.values.showOrders.playback == .oldest)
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
