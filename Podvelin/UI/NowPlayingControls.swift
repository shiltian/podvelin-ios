import AVKit
import SwiftUI
import UIKit

struct PlaybackScrubber: View {
  @Environment(PodvelinModel.self) private var model
  @State private var draft: Double?

  var body: some View {
    let duration = model.playback.duration
    let elapsed = draft ?? model.playback.position

    VStack(spacing: 0) {
      if duration.isFinite && duration > 0 {
        Slider(
          // Reads the drag and the player as they are now, not as this view last drew them:
          // with a value from then, a drag can end without the slider reporting it.
          value: Binding(
            get: { min(max(draft ?? model.playback.position, 0), duration) },
            set: {
              if draft == nil {
                model.playback.seek(to: $0)
              } else {
                draft = $0
              }
            }
          ),
          in: 0...duration,
          onEditingChanged: { dragging in
            if dragging {
              draft = model.playback.position
            } else if let target = draft {
              model.playback.seek(to: target)
              draft = nil
            }
          }
        )
        .tint(.white)
        .frame(minHeight: 36)
        .accessibilityLabel("Playback position")
        .accessibilityValue(PodvelinStyle.time(elapsed))
      }

      HStack {
        Text(PodvelinStyle.time(elapsed))
          .accessibilityLabel("Elapsed \(PodvelinStyle.time(elapsed))")
        Spacer()
        if model.playback.isWaitingForConnection {
          Text("Waiting for connection")
            .minimumScaleFactor(0.4)
          Spacer()
        }
        if duration > 0 {
          let left = PodvelinStyle.time(max(0, duration - elapsed))
          Text("−" + left)
            .accessibilityLabel("Remaining \(left)")
        }
      }
      .font(.caption.weight(.medium).monospacedDigit())
      .lineLimit(1)
      .foregroundStyle(.white.opacity(0.6))
    }
    .onChange(of: model.playback.currentEntryID) { _, _ in draft = nil }
  }
}

/// Why the episode stopped or didn't start, where it reads with the control that tries
/// again. It goes once the episode plays or another takes its place.
struct PlaybackIssueStatus: View {
  @Environment(PodvelinModel.self) private var model

  var body: some View {
    if let message = model.playback.errorMessage {
      Label(message, systemImage: "exclamationmark.circle")
        .font(.footnote.weight(.medium))
        .foregroundStyle(.white.opacity(0.85))
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
    }
  }
}

/// Skip back, play or pause, and skip forward as plain glyphs, like the system players.
struct PlaybackTransport: View {
  @Environment(PodvelinModel.self) private var model
  @ScaledMetric(relativeTo: .largeTitle) private var playSize = 44
  var compact = false

  var body: some View {
    let state = model.playback.controlState
    HStack(spacing: compact ? 28 : 44) {
      Button {
        model.playback.skip(by: -PlaybackController.rewindInterval)
      } label: {
        Image(systemName: "gobackward.15")
          .font(.system(size: compact ? 26 : 30, weight: .medium))
          .frame(width: 56, height: 56)
          .contentShape(.rect)
      }
      .accessibilityLabel("Skip back 15 seconds")

      Button {
        model.playback.togglePlayback()
      } label: {
        PlaybackGlyph(state: state, spinnerTint: .white)
          .font(.system(size: min(playSize, compact ? 38 : 52), weight: .semibold))
          .controlSize(.large)
          .contentTransition(.symbolEffect(.replace))
          .frame(width: 72, height: 72)
          .contentShape(.rect)
      }
      .accessibilityLabel(Text(state.actionTitle()))

      Button {
        model.playback.skip(by: PlaybackController.forwardInterval)
      } label: {
        Image(systemName: "goforward.30")
          .font(.system(size: compact ? 26 : 30, weight: .medium))
          .frame(width: 56, height: 56)
          .contentShape(.rect)
      }
      .accessibilityLabel("Skip forward 30 seconds")
    }
    .buttonStyle(.plain)
    .foregroundStyle(.white)
    .frame(maxWidth: .infinity)
  }
}

/// Speed, transcript, output, sleep timer, gain, and queue in one row of borderless tools.
/// Transcript and Queue show and hide theirs, and are highlighted while it shows.
struct PlayerToolbar: View {
  @Environment(PodvelinModel.self) private var model
  let wide: Bool
  let showsTranscript: Bool
  let toggleTranscript: () -> Void
  let showGain: () -> Void
  let showsQueue: Bool
  let toggleQueue: () -> Void
  private static let iconColor = Color.white.opacity(0.75)

  var body: some View {
    let gain = model.playback.gain
    let gainAvailable = model.playback.isGainAvailable
    HStack(spacing: wide ? 12 : 0) {
      RateMenu()
        .frame(maxWidth: wide ? nil : .infinity)
      if !wide { transcript }
      AudioOutputPicker()
        .frame(width: 44, height: 44)
        .frame(maxWidth: wide ? nil : .infinity)
        .accessibilityLabel("Output")
      SleepTimerMenu()
        .frame(maxWidth: wide ? nil : .infinity)
      Button(action: showGain) {
        Image(systemName: gain != 0 && gainAvailable ? "dial.high.fill" : "dial.medium")
          .frame(width: 44, height: 44)
          .contentShape(.rect)
      }
      .accessibilityLabel("Gain")
      .accessibilityValue(gainAvailable ? Text(PodvelinStyle.gain(gain)) : Text("Unavailable"))
      .frame(maxWidth: wide ? nil : .infinity)
      if wide {
        Spacer()
        transcript
      }
      toggle("Queue", systemImage: "list.bullet", isOn: showsQueue, action: toggleQueue)
    }
    .font(.title3.weight(.medium))
    .buttonStyle(.plain)
    .foregroundStyle(Self.iconColor)
    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
  }

  private var transcript: some View {
    toggle(
      "Transcript", systemImage: "quote.bubble", isOn: showsTranscript, action: toggleTranscript)
  }

  private func toggle(
    _ title: LocalizedStringKey, systemImage: String, isOn: Bool, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: systemImage)
        .foregroundStyle(isOn ? .black : Self.iconColor)
        .frame(width: 36, height: 36)
        .background(isOn ? .white : .clear, in: .rect(cornerRadius: 9))
        .frame(width: 44, height: 44)
        .contentShape(.rect)
    }
    .accessibilityLabel(title)
    .accessibilityAddTraits(isOn ? .isSelected : [])
    .frame(maxWidth: wide ? nil : .infinity)
  }
}

/// Tapping the speed lists the speeds. Swiping across it moves it one speed: right faster, left
/// slower.
struct RateMenu: View {
  @Environment(PodvelinModel.self) private var model

  var body: some View {
    let playback = model.playback
    Menu {
      Picker(
        "Playback Speed",
        selection: Binding(get: { playback.rate }, set: { playback.setRate($0) })
      ) {
        ForEach(PlaybackController.rates, id: \.self) { rate in
          Text(PodvelinStyle.rate(rate)).tag(rate)
        }
      }
    } label: {
      // One line at any text size, in the toolbar's narrowest space.
      Text(PodvelinStyle.rate(playback.rate))
        .font(.subheadline.weight(.semibold).monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .padding(.horizontal, 8)
        .frame(minWidth: 44, minHeight: 28)
        .overlay(
          RoundedRectangle(cornerRadius: 7).strokeBorder(.foreground.opacity(0.5), lineWidth: 1.5)
        )
        .frame(minHeight: 44)
        .contentShape(.rect)
    }
    .gesture(SwipeAcross { playback.adjustRate(faster: $0) })
    .accessibilityLabel("Playback speed")
    .accessibilityValue(PodvelinStyle.rate(playback.rate))
    .accessibilityAdjustableAction { direction in
      switch direction {
      case .increment: playback.adjustRate(faster: true)
      case .decrement: playback.adjustRate(faster: false)
      @unknown default: break
      }
    }
  }
}

/// A swipe across the speed button, which the menu waits on. A finger that rests a moment before
/// it moves would otherwise open the menu, which no SwiftUI gesture can hold back.
private struct SwipeAcross: UIGestureRecognizerRepresentable {
  let swiped: (_ faster: Bool) -> Void

  func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

  func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
    let pan = UIPanGestureRecognizer()
    pan.delegate = context.coordinator
    return pan
  }

  func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
    // From where the finger landed: the pan's own translation starts only once it begins, by
    // when a quick swipe has gone all the way.
    let across = pan.location(in: nil).x - context.coordinator.landed.x
    guard pan.state == .ended, across != 0 else { return }
    swiped(across > 0)
  }

  final class Coordinator: NSObject, UIGestureRecognizerDelegate {
    fileprivate var landed = CGPoint.zero

    func gestureRecognizer(
      _ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch
    ) -> Bool {
      if recognizer.numberOfTouches == 0 { landed = touch.location(in: nil) }
      return true
    }

    // Only across: a drag up or down goes on to whatever else follows the finger.
    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
      guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
      let moved = pan.translation(in: pan.view)
      return abs(moved.x) > abs(moved.y)
    }

    // Everything else under the finger, the menu's press among it, waits until the touch is no
    // swipe: a tap still opens the menu, and a held press does when it lifts.
    func gestureRecognizer(
      _ recognizer: UIGestureRecognizer,
      shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
      true
    }
  }
}

/// The time left reads the same to VoiceOver as on screen, when the timer is focused.
private struct SleepTimerMenu: View {
  @Environment(PodvelinModel.self) private var model
  private let presets = [5, 10, 15, 30, 45, 60]

  var body: some View {
    let timer = model.playback.sleepTimer.mode
    switch timer {
    case .countdown(let expires):
      TimelineView(.periodic(from: .now, by: 1)) { _ in
        let remaining = ContinuousClock.now.duration(to: expires).components
        let seconds = max(0, remaining.seconds + (remaining.attoseconds > 0 ? 1 : 0))
        let spoken = Duration.seconds(seconds).formatted(
          .units(allowed: [.hours, .minutes, .seconds], width: .wide))
        menu(timer) {
          Text(PodvelinStyle.time(Double(seconds)))
            .font(.footnote.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white)
        }
        .accessibilityValue(Text("\(spoken) remaining"))
      }
    case .endOfEpisode:
      menu(timer) { Image(systemName: "moon.fill").foregroundStyle(.white) }
        .accessibilityValue(Text("End of Episode"))
    case nil:
      menu(timer) { Image(systemName: "moon") }
        .accessibilityValue(Text("Off"))
    }
  }

  private func menu(
    _ timer: SleepTimer.Mode?, @ViewBuilder label: () -> some View
  ) -> some View {
    Menu {
      ForEach(presets, id: \.self) { minutes in
        let duration = Duration.seconds(minutes * 60)
        Button(duration.formatted(.units(allowed: [.minutes], width: .wide))) {
          model.playback.setSleepTimer(after: duration)
        }
      }
      Button("End of Episode", systemImage: "moon") {
        model.playback.sleepAtEpisodeEnd()
      }
      if timer != nil {
        Button("Turn Off Timer", systemImage: "xmark") {
          model.playback.sleepTimer.cancel()
        }
      }
    } label: {
      label()
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(.rect)
    }
    .accessibilityLabel("Sleep timer")
  }
}

private struct AudioOutputPicker: UIViewRepresentable {
  func makeUIView(context: Context) -> AVRoutePickerView {
    let view = AVRoutePickerView()
    view.activeTintColor = .white
    view.tintColor = UIColor.white.withAlphaComponent(0.75)
    view.prioritizesVideoDevices = false
    return view
  }

  func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
