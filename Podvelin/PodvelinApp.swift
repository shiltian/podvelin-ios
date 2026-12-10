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
        .environment(delegate.model)
        .modelContainer(delegate.model.container)
        .tint(PodvelinStyle.accent)
    }
  }
}

@MainActor
final class PodvelinDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
  static let sharedModel = PodvelinModel()
  private nonisolated static let refreshIdentifier = AppIdentifier.scoped("refresh")
  private nonisolated static let log = Logger(category: "BackgroundRefresh")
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
      // The next refresh is scheduled before anything else, so it comes even if the system ends
      // the app during this one.
      await Self.scheduleRefresh(ifNeeded: model.automation.needsBackgroundRefresh)
      // Transfers the system kept are picked up before refreshing, as on launch, so ones the
      // refresh removes are also stopped.
      await model.downloads.reconcile()
      await model.refreshFollowedShows(automationOnly: true)
      if !Task.isCancelled { task.setTaskCompleted(success: true) }
    }
    // Canceled work can still wait for a feed that something else loads too, such as CarPlay, and
    // the system can end an app that doesn't say at once that it stopped.
    task.expirationHandler = {
      work.cancel()
      task.setTaskCompleted(success: false)
    }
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
