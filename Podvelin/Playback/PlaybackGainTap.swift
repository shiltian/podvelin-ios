import AVFoundation
import MediaToolbox
import Synchronization

/// The render callback owns smoothing and limiter state. Playback commands only
/// write the atomic target; no allocation, locking, or I/O on the render thread.
final class PlaybackGainTap: @unchecked Sendable {
  static let range: ClosedRange<Double> = -12...12
  private static let ceiling: Float = 0.89125094  // −1 dBFS sample peak

  private let target = Atomic<Float>(1)
  private let supportsFormat = Atomic<Bool>(true)
  private let processedBuffers = Atomic<UInt>(0)
  private var smoothing: Float = 0
  private var release: Float = 0
  private var gain: Float = 1
  private var limiter: Float = 1

  var hasUnsupportedFormat: Bool { !supportsFormat.load(ordering: .relaxed) }
  var bufferCount: UInt { processedBuffers.load(ordering: .relaxed) }

  func setDecibels(_ value: Double) {
    let bounded = min(Self.range.upperBound, max(Self.range.lowerBound, value))
    target.store(Float(pow(10, bounded / 20)), ordering: .relaxed)
  }

  func audioMix(track: AVAssetTrack?) throws -> AVAudioMix {
    var callbacks = MTAudioProcessingTapCallbacks(
      version: kMTAudioProcessingTapCallbacksVersion_0,
      clientInfo: Unmanaged.passUnretained(self).toOpaque(),
      init: { _, info, storage in
        if let info {
          storage.pointee = Unmanaged<PlaybackGainTap>.fromOpaque(info).retain().toOpaque()
        }
      },
      finalize: { tap in
        Unmanaged<PlaybackGainTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
      },
      prepare: { tap, _, format in
        Unmanaged<PlaybackGainTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
          .takeUnretainedValue().prepare(format.pointee)
      },
      unprepare: nil,
      process: { tap, requested, _, buffers, actual, flags in
        let status = MTAudioProcessingTapGetSourceAudio(tap, requested, buffers, flags, nil, actual)
        guard status == noErr else {
          actual.pointee = 0
          return
        }
        Unmanaged<PlaybackGainTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
          .takeUnretainedValue().process(buffers, frames: actual.pointee)
      }
    )
    var tap: MTAudioProcessingTap?
    let parameters = AVMutableAudioMixInputParameters(track: track)
    let status: OSStatus
    if track == nil {
      parameters.trackID = AVAudioMixInputParametersTrackID.mixID.rawValue
      status = MTAudioProcessingTapCreateWithPreferredFormat(
        kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, nil, &tap
      )
    } else {
      status = MTAudioProcessingTapCreate(
        kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap
      )
    }
    guard status == noErr, let tap else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    parameters.audioTapProcessor = tap
    let mix = AVMutableAudioMix()
    mix.inputParameters = [parameters]
    return mix
  }

  private func prepare(_ format: AudioStreamBasicDescription) {
    let formatMask =
      kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsBigEndian
    let nativeFloat =
      kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian
    let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
    let channels = planar ? 1 : Int(format.mChannelsPerFrame)
    let supported =
      format.mFormatID == kAudioFormatLinearPCM
      && format.mFormatFlags & formatMask == nativeFloat
      && format.mBitsPerChannel == 32
      && Int(format.mBytesPerFrame) == channels * MemoryLayout<Float>.stride
      && channels > 0
      && format.mSampleRate.isFinite
      && format.mSampleRate > 0
    supportsFormat.store(supported, ordering: .relaxed)
    guard supported else { return }
    let rate = Float(format.mSampleRate)
    smoothing = 1 - exp(-1 / (0.012 * rate))
    release = 1 - exp(-1 / (0.050 * rate))
    gain = target.load(ordering: .relaxed)
    limiter = 1
  }

  private func process(_ buffers: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
    guard frames > 0, !hasUnsupportedFormat else { return }
    let audio = UnsafeMutableAudioBufferListPointer(buffers)
    guard !audio.isEmpty else { return }
    for buffer in audio {
      guard buffer.mData != nil, buffer.mNumberChannels > 0,
        frames <= Int(buffer.mDataByteSize)
          / (Int(buffer.mNumberChannels) * MemoryLayout<Float>.stride)
      else { return }
    }
    _ = processedBuffers.wrappingAdd(1, ordering: .relaxed)
    let requested = target.load(ordering: .relaxed)
    // Neutral gain passes the source audio through unchanged once its ramp settles.
    if requested == 1, abs(gain - 1) < 0.000_001 {
      gain = 1
      limiter = 1
      return
    }
    for frame in 0..<frames {
      gain += (requested - gain) * smoothing
      if gain > 1 {
        let amplifiedPeak = peak(in: audio, frame: frame) * gain
        let required = amplifiedPeak > Self.ceiling ? Self.ceiling / amplifiedPeak : 1
        limiter = min(required, limiter + (1 - limiter) * release)
      } else {
        limiter = 1
      }
      let multiplier = gain * limiter
      for buffer in audio {
        let samples = buffer.mData!.assumingMemoryBound(to: Float.self)
        let channelCount = Int(buffer.mNumberChannels)
        let offset = frame * channelCount
        for channel in 0..<channelCount {
          samples[offset + channel] *= multiplier
        }
      }
    }
  }

  private func peak(in audio: UnsafeMutableAudioBufferListPointer, frame: Int) -> Float {
    var maximum: Float = 0
    for buffer in audio {
      let samples = buffer.mData!.assumingMemoryBound(to: Float.self)
      let channelCount = Int(buffer.mNumberChannels)
      let offset = frame * channelCount
      for channel in 0..<channelCount {
        maximum = max(maximum, abs(samples[offset + channel]))
      }
    }
    return maximum
  }
}
