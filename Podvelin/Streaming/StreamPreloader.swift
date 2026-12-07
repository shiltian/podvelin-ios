import AVFoundation
import Foundation
import Synchronization

/// Loads the start of the stream that plays next into the cache, so it plays at once when the
/// one playing ends. A player that never plays loads it, since only a player knows which parts
/// of the media it needs to start from a time.
@MainActor
final class StreamPreloader {
  struct Target: Equatable, Sendable {
    let source: URL
    let listedType: String?
    let position: Double
  }

  /// How much plays from what's loaded while the rest loads.
  private static let buffer = 30.0
  private static let patience: Duration = .seconds(60)

  private let streams: StreamCache
  private var target: Target?
  private(set) var loading: Task<Void, Never>?

  init(streams: StreamCache) {
    self.streams = streams
  }

  isolated deinit {
    loading?.cancel()
  }

  /// Loads a stream unless it did already, instead of any other. With nil it stops loading.
  func load(_ target: Target?) {
    guard target != self.target else { return }
    self.target = target
    loading?.cancel()
    loading = target.map { target in
      Task { [streams] in await Self.load(target, into: streams) }
    }
  }

  private static func load(_ target: Target, into streams: StreamCache) async {
    guard !Task.isCancelled else { return }
    let failed = Mutex(false)
    guard
      let stream = await streams.openAhead(
        target.source, listedType: target.listedType,
        onFailure: { _ in failed.withLock { $0 = true } })
    else { return }
    let player = AVPlayer()
    player.allowsExternalPlayback = false
    let deadline = ContinuousClock.now + patience
    func waits(until isDone: () -> Bool) async -> Bool {
      while !isDone() {
        guard !failed.withLock({ $0 }), player.currentItem?.status != .failed,
          ContinuousClock.now < deadline, (try? await Task.sleep(for: .milliseconds(100))) != nil
        else { return false }
      }
      return true
    }
    _ = try? await stream.asset.loadTracks(withMediaType: .audio)
    if !Task.isCancelled {
      let item = AVPlayerItem(asset: stream.asset)
      item.preferredForwardBufferDuration = buffer
      player.replaceCurrentItem(with: item)
      if await waits(until: { item.status == .readyToPlay }) {
        let start = CMTime(seconds: target.position, preferredTimescale: 600)
        if target.position > 0 {
          await item.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        let end = min(target.position + buffer, item.duration.seconds) - 1
        _ = await waits {
          item.loadedTimeRanges.contains {
            let loaded = $0.timeRangeValue
            return loaded.start.seconds <= target.position + 1 && loaded.end.seconds >= end
          }
        }
      }
      player.replaceCurrentItem(with: nil)
    }
    await streams.close(stream)
  }
}
