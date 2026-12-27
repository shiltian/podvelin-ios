import Foundation
import OSLog
import WatchConnectivity

/// Sends the counterpart app, on the iPhone or the watch, this side's latest state. The system
/// keeps the last one sent and delivers it once the two can reach each other.
final class WatchChannel: NSObject, WCSessionDelegate, Sendable {
  private static let key = "state"
  private static let log = Logger(category: "WatchChannel")

  private let onReceive: @MainActor @Sendable (Data) -> Void
  private let onReady: @MainActor @Sendable () -> Void

  /// `onReady` is called when there's a counterpart to send to, and again when that changes.
  init(
    onReceive: @escaping @MainActor @Sendable (Data) -> Void,
    onReady: @escaping @MainActor @Sendable () -> Void
  ) {
    self.onReceive = onReceive
    self.onReady = onReady
  }

  func activate() {
    guard WCSession.isSupported() else { return }
    WCSession.default.delegate = self
    WCSession.default.activate()
  }

  var hasCounterpart: Bool {
    guard WCSession.isSupported(), WCSession.default.activationState == .activated else {
      return false
    }
    #if os(iOS)
      return WCSession.default.isPaired && WCSession.default.isWatchAppInstalled
    #else
      return true
    #endif
  }

  /// Sends a state in place of the last one. Returns whether the system took it.
  @discardableResult
  func send(_ state: some Encodable) -> Bool {
    guard hasCounterpart else { return false }
    do {
      try WCSession.default.updateApplicationContext([Self.key: WatchMessage.encode(state)])
      return true
    } catch {
      Self.log.error("Could not send to the counterpart: \(error.localizedDescription)")
      return false
    }
  }

  func session(
    _ session: WCSession, activationDidCompleteWith state: WCSessionActivationState,
    error: (any Error)?
  ) {
    guard state == .activated else {
      Self.log.error("Could not activate: \(error?.localizedDescription ?? "no reason given")")
      return
    }
    // What arrived last while this app wasn't running.
    receive(session.receivedApplicationContext)
    Task { @MainActor in onReady() }
  }

  func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
    receive(context)
  }

  private func receive(_ context: [String: Any]) {
    guard let data = context[Self.key] as? Data else { return }
    Task { @MainActor in onReceive(data) }
  }

  #if os(iOS)
    func sessionDidBecomeInactive(_ session: WCSession) {}

    /// Another watch took over from the one that was paired.
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    func sessionWatchStateDidChange(_ session: WCSession) {
      Task { @MainActor in onReady() }
    }
  #endif
}
