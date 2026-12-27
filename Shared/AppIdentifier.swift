import Foundation
import OSLog

/// Identifiers derived from the bundle so logging, background tasks, and transfer sessions
/// stay consistent with the signed app.
enum AppIdentifier {
  static let bundle = Bundle.main.bundleIdentifier ?? "me.tianshilei.Podvelin"

  static func scoped(_ name: String) -> String { bundle + "." + name }
}

extension Logger {
  init(category: String) {
    self.init(subsystem: AppIdentifier.bundle, category: category)
  }
}
