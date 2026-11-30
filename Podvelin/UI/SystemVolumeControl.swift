import AVFAudio
import MediaPlayer
import SwiftUI
import UIKit

struct SystemVolumeControl: View {
  private static let height: CGFloat = 44

  var body: some View {
    volumeRow
      .frame(maxWidth: .infinity)
      .frame(height: Self.height)
  }

  #if targetEnvironment(simulator)
    private static let previewVolume = Double(AVAudioSession.sharedInstance().outputVolume)

    private var volumeRow: some View {
      HStack(spacing: 11) {
        Image(systemName: "speaker.wave.2")
          .font(.footnote.weight(.medium))
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
        Slider(value: .constant(Self.previewVolume))
          .disabled(true)
          .accessibilityLabel("System volume")
          .accessibilityHint("Adjusts on iPhone")
      }
    }
  #else
    private var volumeRow: some View {
      NativeVolumeControl()
    }
  #endif
}

private struct NativeVolumeControl: UIViewRepresentable {
  func makeUIView(context: Context) -> VolumeRow {
    VolumeRow(frame: .zero)
  }

  func updateUIView(_ view: VolumeRow, context: Context) {}

  final class VolumeRow: UIView {
    // iOS 27 can draw its volume track above the midpoint while returning an
    // empty track rectangle. In that layout the track is 9 points from the top.
    private static let unreportedTrackCenter: CGFloat = 9

    private let speaker = UIImageView(
      image: UIImage(
        systemName: "speaker.wave.2",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)
      )
    )
    private let volume = MPVolumeView(frame: .zero)

    override init(frame: CGRect) {
      super.init(frame: frame)
      clipsToBounds = true
      speaker.contentMode = .center
      speaker.tintColor = .secondaryLabel
      speaker.accessibilityElementsHidden = true
      volume.tintColor = UIColor(PodvelinStyle.mint)
      addSubview(speaker)
      addSubview(volume)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("Use init(frame:)")
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      let iconSize: CGFloat = 18
      let inset = iconSize + 11
      let leftToRight = effectiveUserInterfaceLayoutDirection == .leftToRight
      volume.frame = CGRect(
        x: bounds.minX + (leftToRight ? inset : 0),
        y: bounds.minY,
        width: max(0, bounds.width - inset),
        height: bounds.height
      )

      let track = volume.volumeSliderRect(forBounds: volume.bounds)
      let trackCenter =
        track.isEmpty
        ? Self.unreportedTrackCenter
        : track.midY - volume.bounds.minY
      volume.frame.origin.y = bounds.midY - trackCenter
      speaker.frame = CGRect(
        x: leftToRight ? bounds.minX : bounds.maxX - iconSize,
        y: bounds.midY - iconSize / 2,
        width: iconSize,
        height: iconSize
      )
    }
  }
}
