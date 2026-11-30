import BackgroundTasks
import OSLog
import SwiftUI
import UIKit
import UserNotifications

@main
struct PodvelinApp: App {
  @UIApplicationDelegateAdaptor(PodvelinDelegate.self) private var delegate

  var body: some Scene {
    WindowGroup {
      PodvelinTabs()
        .task { await delegate.model.restorePlayback() }
        .environment(delegate.model)
        .tint(PodvelinStyle.accent)
    }
  }
}

@MainActor
final class PodvelinDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
  static let sharedModel = PodvelinModel()
  private nonisolated static let refreshIdentifier = "com.podvelin.Podvelin.refresh"
  private nonisolated static let log = Logger(
    subsystem: "com.podvelin.Podvelin", category: "BackgroundRefresh")
  let model = PodvelinDelegate.sharedModel

  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    UNUserNotificationCenter.current().delegate = self
    BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshIdentifier, using: .main) {
      [weak self] task in
      MainActor.assumeIsolated {
        guard let self, let refresh = task as? BGAppRefreshTask else {
          task.setTaskCompleted(success: false)
          return
        }
        self.refreshShows(task: refresh)
      }
    }
    return true
  }

  @concurrent
  nonisolated static func scheduleRefresh(ifNeeded enabled: Bool) async {
    guard enabled else {
      BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: refreshIdentifier)
      return
    }
    let request = BGAppRefreshTaskRequest(identifier: refreshIdentifier)
    request.earliestBeginDate = Date.now.addingTimeInterval(30 * 60)
    do {
      try await BGTaskScheduler.shared.submitTaskRequest(request)
    } catch {
      log.debug("Background refresh unavailable: \(error.localizedDescription)")
    }
  }

  private func refreshShows(task: BGAppRefreshTask) {
    let work = Task {
      await model.loadNewEpisodes(automationOnly: true)
      await Self.scheduleRefresh(ifNeeded: model.needsBackgroundRefresh)
      task.setTaskCompleted(success: !Task.isCancelled)
    }
    task.expirationHandler = { work.cancel() }
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions {
    [.banner, .list, .sound]
  }

  func application(
    _ application: UIApplication,
    handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
  ) {
    model.downloads.reconnect(identifier: identifier, completion: completionHandler)
  }
}
