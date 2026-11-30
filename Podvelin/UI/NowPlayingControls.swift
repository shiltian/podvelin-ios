import AVKit
import SwiftUI

struct PlaybackScrubber: View {
  @Environment(PodvelinModel.self) private var model
  @State private var draft: Double?
  var compact = false

  var body: some View {
    let duration = model.playback.duration
    let elapsed = draft ?? model.playback.position

    VStack(spacing: 0) {
      if duration.isFinite && duration > 0 {
        Slider(
          value: Binding(
            get: { min(max(elapsed, 0), duration) },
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
        .frame(minHeight: 44)
        .accessibilityLabel("Playback position")
        .accessibilityValue(PodvelinStyle.time(elapsed))
      }

      HStack {
        Text(PodvelinStyle.time(elapsed))
          .accessibilityLabel("Elapsed \(PodvelinStyle.time(elapsed))")
        Spacer()
        if duration > 0 {
          let left = PodvelinStyle.time(max(0, duration - elapsed))
          Text("−" + left)
            .accessibilityLabel("Remaining \(left)")
        }
      }
      .font((compact ? Font.caption : .footnote).monospacedDigit())
      .lineLimit(1)
      .minimumScaleFactor(0.8)
      .foregroundStyle(.secondary)
    }
    .onChange(of: model.playback.currentEntryID) { _, _ in draft = nil }
  }
}

struct PlaybackTransport: View {
  @Environment(PodvelinModel.self) private var model
  @ScaledMetric(relativeTo: .title) private var playSize = 64
  var compact = false

  var body: some View {
    let size = min(playSize, compact ? 52 : 88)
    HStack(spacing: compact ? 14 : 29) {
      Button {
        model.playback.skip(by: -PlaybackController.rewindInterval)
      } label: {
        Image(systemName: "gobackward.15").font(.title)
          .frame(minWidth: 52, minHeight: 46)
          .contentShape(.rect)
      }
      .accessibilityLabel("Skip back 15 seconds")

      let state = model.playback.controlState
      Button {
        model.playback.togglePlayback()
      } label: {
        PlaybackGlyph(state: state, spinnerTint: PlayerBackdrop.base)
          .font(.title2.weight(.semibold))
          .foregroundStyle(PlayerBackdrop.base)
          .frame(width: size + 12, height: size)
          .background(PodvelinStyle.mint, in: .rect(cornerRadius: 22))
          .contentShape(.rect(cornerRadius: 22))
      }
      .accessibilityLabel(Text(state.actionTitle()))

      Button {
        model.playback.skip(by: PlaybackController.forwardInterval)
      } label: {
        Image(systemName: "goforward.30").font(.title)
          .frame(minWidth: 52, minHeight: 46)
          .contentShape(.rect)
      }
      .accessibilityLabel("Skip forward 30 seconds")
    }
    .buttonStyle(.plain)
    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    .foregroundStyle(.white)
    .frame(maxWidth: .infinity)
  }
}

struct RateMenu: View {
  @Environment(PodvelinModel.self) private var model
  var showsIcon = false
  var usesDefault = false

  var body: some View {
    let playback = model.playback
    let rate = usesDefault ? playback.defaultRate : playback.rate
    Menu {
      Picker(
        "Playback Speed",
        selection: Binding(
          get: { usesDefault ? playback.defaultRate : playback.rate },
          set: { usesDefault ? playback.setDefaultRate($0) : playback.setRate($0) })
      ) {
        ForEach(PlaybackController.rates, id: \.self) { rate in
          Text(PodvelinStyle.rate(rate)).tag(rate)
        }
      }
    } label: {
      if showsIcon {
        Label(PodvelinStyle.rate(rate), systemImage: "speedometer")
          .monospacedDigit()
      } else {
        Text(PodvelinStyle.rate(rate)).monospacedDigit()
      }
    }
    .accessibilityLabel("Playback speed")
    .accessibilityValue(PodvelinStyle.rate(rate))
  }
}

struct PlaybackOptions: View {
  @Environment(PodvelinModel.self) private var model
  var compact = false
  let showGain: () -> Void

  var body: some View {
    Group {
      if compact {
        compactOptions
      } else {
        ViewThatFits(in: .horizontal) {
          options(compact: false)
          compactOptions
        }
      }
    }
    .buttonStyle(PlaybackOptionStyle())
  }

  private var compactOptions: some View {
    options(compact: true)
      .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
  }

  private func options(compact: Bool) -> some View {
    let gain = model.playback.gain
    let available = model.playback.isGainAvailable
    let value = gain != 0 && available ? PodvelinStyle.gain(gain) : nil
    let title = value.map { Text($0).monospacedDigit() } ?? Text("Gain")

    return HStack(spacing: 8) {
      RateMenu(showsIcon: !compact)
      Button(action: showGain) {
        if compact {
          if value != nil {
            title
          } else {
            Image(systemName: "dial.medium")
          }
        } else {
          Label {
            title
          } icon: {
            Image(systemName: "dial.medium")
          }
        }
      }
      .accessibilityLabel("Gain")
      .accessibilityValue(available ? Text(PodvelinStyle.gain(gain)) : Text("Unavailable"))
      SleepTimerMenu(compact: compact)
    }
  }
}

private struct PlaybackOptionStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(.white)
      .lineLimit(1)
      .minimumScaleFactor(0.8)
      .padding(.horizontal, 8)
      .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
      .background(.white.opacity(configuration.isPressed ? 0.16 : 0.075), in: .capsule)
      .overlay {
        Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1)
          .allowsHitTesting(false)
      }
      .contentShape(.capsule)
  }
}

private struct SleepTimerMenu: View {
  @Environment(PodvelinModel.self) private var model
  private let presets = [5, 10, 15, 30, 45, 60]
  var compact = false

  var body: some View {
    let timer = model.playback.sleepTimer
    let status: Text =
      switch timer {
      case .scheduled: Text("Countdown active")
      case .endOfEpisode: Text("When this episode ends")
      case nil: Text("Off")
      }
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
          model.playback.clearSleepTimer()
        }
      }
    } label: {
      switch timer {
      case .scheduled(let expires):
        TimelineView(.periodic(from: .now, by: 1)) { _ in
          let remaining = ContinuousClock.now.duration(to: expires).components
          let seconds = max(0, remaining.seconds + (remaining.attoseconds > 0 ? 1 : 0))
          let time = Text(PodvelinStyle.time(Double(seconds))).monospacedDigit()
          if compact {
            time
          } else {
            Label {
              time
            } icon: {
              Image(systemName: "moon.fill")
            }
          }
        }
      case .endOfEpisode:
        timerLabel("Episode End", systemImage: "moon.fill")
      case nil:
        timerLabel("Sleep", systemImage: "moon")
      }
    }
    .accessibilityLabel("Sleep timer")
    .accessibilityValue(status)
  }

  @ViewBuilder
  private func timerLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
    if compact {
      Image(systemName: systemImage)
    } else {
      Label(title, systemImage: systemImage)
    }
  }
}

struct PlaybackTools: View {
  var compact = false
  let showTranscript: () -> Void
  let showQueue: () -> Void

  var body: some View {
    let dockLayout =
      compact
      ? AnyLayout(HStackLayout(spacing: 0))
      : AnyLayout(VStackLayout(spacing: 0))

    dockLayout {
      SystemVolumeControl()
        .padding(.horizontal, compact ? 10 : 15)
        .frame(minWidth: compact ? 108 : nil, maxWidth: compact ? 175 : .infinity)

      if !compact {
        Rectangle()
          .fill(.white.opacity(0.09))
          .frame(height: 1)
          .accessibilityHidden(true)
      }

      HStack(spacing: 0) {
        Button(action: showTranscript) {
          Label("Transcript", systemImage: "text.quote")
            .labelStyle(PlaybackToolLabelStyle(showsTitle: !compact))
        }
        .accessibilityLabel("Transcript")

        VStack(spacing: 1) {
          AudioOutputPicker().frame(width: 44, height: 44)
          if !compact {
            Text("Output")
              .font(.caption.weight(.medium))
              .accessibilityHidden(true)
          }
        }
        .frame(minWidth: 44, maxWidth: .infinity)

        Button(action: showQueue) {
          Label("Queue", systemImage: "list.bullet")
            .labelStyle(PlaybackToolLabelStyle(showsTitle: !compact))
        }
        .accessibilityLabel("Queue")
      }
      .buttonStyle(.plain)
      .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
      .padding(.vertical, compact ? 0 : 5)
    }
    .background(.white.opacity(0.065), in: .rect(cornerRadius: 20))
    .overlay {
      RoundedRectangle(cornerRadius: 20)
        .strokeBorder(.white.opacity(0.11), lineWidth: 1)
        .allowsHitTesting(false)
    }
  }
}

private struct PlaybackToolLabelStyle: LabelStyle {
  let showsTitle: Bool

  func makeBody(configuration: Configuration) -> some View {
    VStack(spacing: 1) {
      configuration.icon
        .font(.title3.weight(.medium))
        .frame(height: 44)
      if showsTitle {
        configuration.title
          .font(.caption.weight(.medium))
          .lineLimit(1)
      }
    }
    .frame(minWidth: 44, maxWidth: .infinity)
    .contentShape(.rect)
  }
}

private struct AudioOutputPicker: UIViewRepresentable {
  func makeUIView(context: Context) -> AVRoutePickerView {
    let view = AVRoutePickerView()
    view.activeTintColor = UIColor(PodvelinStyle.mint)
    view.tintColor = .white
    view.prioritizesVideoDevices = false
    return view
  }

  func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
