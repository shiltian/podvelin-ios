import Foundation

@MainActor
final class StoreOperations {
  private var tail: Task<Void, Never>?

  @discardableResult
  func enqueue<Value: Sendable>(_ operation: @escaping @MainActor () async throws -> Value)
    -> Task<Value, Error>
  {
    let predecessor = tail
    let task = Task {
      await predecessor?.value
      return try await operation()
    }
    tail = Task { _ = await task.result }
    return task
  }
}
