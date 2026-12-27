import SwiftUI
import Testing
import UIKit

@testable import Podvelin

@MainActor
struct ScreenWakeTests {
  @Observable
  final class Stage {
    var episode: String?
  }

  private struct Transcript: View {
    let stage: Stage

    var body: some View {
      ZStack {
        if let episode = stage.episode {
          Text(episode).keepsScreenAwake().id(episode)
        }
      }
    }
  }

  /// The screen stays awake from one transcript to the next, and no longer than they show.
  @Test func staysAwakeWhileShown() async throws {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let stage = Stage()
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIHostingController(rootView: Transcript(stage: stage))
    window.isHidden = false
    defer { window.isHidden = true }
    try await settle()
    #expect(!UIApplication.shared.isIdleTimerDisabled)

    for episode in ["first", "second"] {
      stage.episode = episode
      try await settle()
      #expect(UIApplication.shared.isIdleTimerDisabled)
    }

    stage.episode = nil
    try await settle()
    #expect(!UIApplication.shared.isIdleTimerDisabled)
  }

  private func settle() async throws {
    try await Task.sleep(for: .milliseconds(500))
  }
}
