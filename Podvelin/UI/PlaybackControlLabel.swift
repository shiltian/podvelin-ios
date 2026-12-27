import SwiftUI

struct PlaybackGlyph: View {
  let state: PlaybackController.ControlState
  let spinnerTint: Color

  var body: some View {
    Group {
      switch state {
      case .waiting:
        ProgressView()
          .controlSize(.small)
          .tint(spinnerTint)
      case .play:
        Image(systemName: "play.fill")
      case .pause:
        Image(systemName: "pause.fill")
      case .retry:
        Image(systemName: "arrow.clockwise")
      }
    }
    .accessibilityHidden(true)
  }
}

struct PlaybackActionLabel: View {
  let state: PlaybackController.ControlState
  let idleTitle: LocalizedStringKey
  let spinnerTint: Color

  var body: some View {
    HStack(spacing: 8) {
      PlaybackGlyph(state: state, spinnerTint: spinnerTint)
        .frame(width: 18, height: 18)
      Text(state.actionTitle(idle: idleTitle))
    }
  }
}

extension PlaybackController.ControlState {
  func actionTitle(idle: LocalizedStringKey = "Play") -> LocalizedStringKey {
    switch self {
    case .play: idle
    case .pause: "Pause"
    case .waiting: "Pause"
    case .retry: "Retry"
    }
  }

  func actionTitle(for title: String) -> Text {
    switch self {
    case .play: Text("Play \(title)")
    case .pause: Text("Pause \(title)")
    case .waiting: Text("Pause \(title)")
    case .retry: Text("Retry \(title)")
    }
  }
}
