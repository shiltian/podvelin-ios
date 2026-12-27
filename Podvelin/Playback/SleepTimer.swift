import Foundation
import Observation

/// Pauses playback after a countdown or at the end of the current episode.
@MainActor
@Observable
final class SleepTimer {
  enum Mode: Equatable, Sendable {
    case countdown(until: ContinuousClock.Instant)
    case endOfEpisode
  }

  private(set) var mode: Mode?
  @ObservationIgnored private var countdown: Task<Void, Never>?
  @ObservationIgnored private let expire: @MainActor () -> Void

  init(expire: @escaping @MainActor () -> Void) {
    self.expire = expire
  }

  isolated deinit {
    countdown?.cancel()
  }

  var stopsAtEpisodeEnd: Bool { mode == .endOfEpisode }

  func start(after interval: Duration) {
    guard interval > .zero else { return }
    let deadline = ContinuousClock.now.advanced(by: interval)
    cancel()
    mode = .countdown(until: deadline)
    countdown = Task { [weak self] in
      try? await Task.sleep(until: deadline, clock: .continuous)
      guard !Task.isCancelled, let self, self.mode == .countdown(until: deadline) else { return }
      self.countdown = nil
      self.mode = nil
      self.expire()
    }
  }

  func stopAtEpisodeEnd() {
    cancel()
    mode = .endOfEpisode
  }

  func cancel() {
    countdown?.cancel()
    countdown = nil
    mode = nil
  }
}
