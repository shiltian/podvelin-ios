import AVFAudio
import MediaPlayer
import SwiftUI
import UIKit

/// The system volume slider between quiet and loud speaker icons.
struct SystemVolumeControl: View {
  private static let height: CGFloat = 36

  var body: some View {
    HStack(spacing: 12) {
      icon("speaker.fill")
      track
      icon("speaker.wave.3.fill")
    }
    .frame(maxWidth: .infinity)
    .frame(height: Self.height)
  }

  private func icon(_ name: String) -> some View {
    Image(systemName: name)
      .font(.caption.weight(.medium))
      // Decoration that keeps to its width, so larger text doesn't crowd the slider.
      .dynamicTypeSize(...DynamicTypeSize.large)
      .foregroundStyle(.white.opacity(0.6))
      .frame(width: 20)
      .accessibilityHidden(true)
  }

  #if targetEnvironment(simulator)
    // The simulator has no hardware volume. Show the control's place without moving it.
    private static let previewVolume = Double(AVAudioSession.sharedInstance().outputVolume)

    private var track: some View {
      Slider(value: .constant(Self.previewVolume))
        .disabled(true)
        .accessibilityLabel("System volume")
        .accessibilityHint("Adjusts on a physical device")
    }
  #else
    private var track: some View {
      NativeVolumeSlider()
    }
  #endif
}

private struct NativeVolumeSlider: UIViewRepresentable {
  func makeUIView(context: Context) -> Container {
    Container(frame: .zero)
  }

  func updateUIView(_ view: Container, context: Context) {}

  /// Centers MPVolumeView's track vertically. iOS 27 can report an empty track rectangle
  /// while drawing the track 9 points from the top.
  final class Container: UIView {
    private static let unreportedTrackCenter: CGFloat = 9
    private let volume = MPVolumeView(frame: .zero)

    override init(frame: CGRect) {
      super.init(frame: frame)
      clipsToBounds = true
      volume.tintColor = .white
      addSubview(volume)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("Use init(frame:)")
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      volume.frame = bounds
      let track = volume.volumeSliderRect(forBounds: volume.bounds)
      let center = track.isEmpty ? Self.unreportedTrackCenter : track.midY - volume.bounds.minY
      volume.frame.origin.y = bounds.midY - center
    }
  }
}
