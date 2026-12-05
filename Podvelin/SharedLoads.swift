import Foundation
import Synchronization

/// Loads shared by everyone who asks for the same thing while it loads, as a feed that
/// several screens refresh or artwork that several rows show. A load stops once none of them
/// waits for it any longer, as when a sheet closes or a row scrolls away, and asking again
/// starts it over.
final class SharedLoads<Key: Hashable & Sendable, Value: Sendable>: Sendable {
  private struct Load {
    let id = UUID()
    let task: Task<Value, any Error>
    var waiting = 1
  }

  private let loads = Mutex<[Key: Load]>([:])

  /// What `work` loads for `key`, from the load already running for it when there is one.
  func value(
    for key: Key, priority: TaskPriority? = nil,
    loading work: @escaping @Sendable () async throws -> Value
  ) async throws -> Value {
    let load = loads.withLock { loads in
      if var running = loads[key] {
        running.waiting += 1
        loads[key] = running
        return running
      }
      let load = Load(task: Task(priority: priority, operation: work))
      loads[key] = load
      return load
    }
    defer {
      loads.withLock { loads in
        if loads[key]?.id == load.id { loads[key] = nil }
      }
    }
    return try await withTaskCancellationHandler {
      try await load.task.value
    } onCancel: {
      stopWaiting(for: load.id, of: key)
    }
  }

  private func stopWaiting(for loadID: UUID, of key: Key) {
    loads.withLock { loads in
      guard var load = loads[key], load.id == loadID else { return }
      load.waiting -= 1
      if load.waiting > 0 {
        loads[key] = load
      } else {
        load.task.cancel()
        loads[key] = nil
      }
    }
  }
}
