import SwiftUI

extension View {
  /// Keeps the screen from dimming and locking on its own while the view shows.
  func keepsScreenAwake() -> some View {
    modifier(KeepsScreenAwake())
  }
}

private struct KeepsScreenAwake: ViewModifier {
  /// The views that keep the screen awake. A view can appear before the one it replaces
  /// disappears, as when the next episode's transcript takes over, so each counts on its own.
  @MainActor private static var showing = Set<UUID>() {
    didSet { UIApplication.shared.isIdleTimerDisabled = !showing.isEmpty }
  }

  @State private var id = UUID()

  func body(content: Content) -> some View {
    content
      .onAppear { Self.showing.insert(id) }
      .onDisappear { Self.showing.remove(id) }
  }
}
