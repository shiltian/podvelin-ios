import BackgroundTasks
import OSLog
import SwiftUI
import Synchronization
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
    // BackgroundTasks supports completing from the expiration handler. Only the caller
    // that claims completion gets to use the task from its queue.
    nonisolated(unsafe) let refresh = task
    let completed = Atomic(false)
    @Sendable func finish(success: Bool, cancelling work: Task<Void, Never>? = nil) {
      guard !completed.exchange(true, ordering: .relaxed) else { return }
      work?.cancel()
      refresh.setTaskCompleted(success: success)
    }

    let work = Task {
      // The next refresh is scheduled before anything else, so it comes even if the system ends
      // the app during this one.
      await Self.scheduleRefresh(ifNeeded: model.automation.needsBackgroundRefresh)
      guard !Task.isCancelled else { return }
      // Transfers the system kept are picked up before refreshing, as on launch, so ones the
      // refresh removes are also stopped.
      await model.downloads.reconcile()
      guard !Task.isCancelled else { return }
      await model.refreshFollowedShows(automationOnly: true)
      finish(success: true)
    }
    // Canceled work can still wait for a feed that something else loads too, such as CarPlay, and
    // the system can end an app that doesn't say at once that it stopped.
    task.expirationHandler = { @Sendable in
      finish(success: false, cancelling: work)
    }
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions {
    [.banner, .list, .sound]
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let release = ReleaseNotification(userInfo: response.notification.request.content.userInfo)
    // The system calls this on the main thread.
    MainActor.assumeIsolated {
      if let release { model.open(release) }
    }
    completionHandler()
  }

  func application(
    _ application: UIApplication,
    handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
  ) {
    model.downloads.reconnect(identifier: identifier, completion: completionHandler)
  }
}
