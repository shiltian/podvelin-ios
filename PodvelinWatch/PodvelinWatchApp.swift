import SwiftUI
import WatchConnectivity

@main
struct PodvelinWatchApp: App {
  @Environment(\.scenePhase) private var scenePhase
  @State private var model = WatchModel.shared

  var body: some Scene {
    WindowGroup {
      RootScreen()
        .environment(model)
        .tint(WatchStyle.accent)
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active { model.becameActive() }
    }
    .backgroundTask(.urlSession(WatchDownloads.sessionIdentifier)) {
      await WatchModel.shared.downloads.finishBackgroundEvents()
    }
    .backgroundTask(.watchConnectivity) {
      _ = await WatchModel.shared
      while WCSession.default.hasContentPending, !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(200))
      }
    }
  }
}
