import SwiftUI

struct PlaybackGlyph: View {
  let state: PlaybackController.ControlState
  var circular = false
  let spinnerTint: Color

  var body: some View {
    Group {
      switch state {
      case .waiting:
        ProgressView()
          .controlSize(.small)
          .tint(spinnerTint)
      case .play:
        Image(systemName: circular ? "play.circle.fill" : "play.fill")
      case .pause:
        Image(systemName: circular ? "pause.circle.fill" : "pause.fill")
      case .retry:
        Image(systemName: circular ? "arrow.clockwise.circle" : "arrow.clockwise")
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
    case .waiting: "Cancel Playback"
    case .retry: "Retry"
    }
  }

  func actionTitle(for episode: PodcastEpisode) -> Text {
    switch self {
    case .play: Text("Play \(episode.title)")
    case .pause: Text("Pause \(episode.title)")
    case .waiting: Text("Cancel playback of \(episode.title)")
    case .retry: Text("Retry \(episode.title)")
    }
  }
}
