import Foundation

/// Persists queue topology atomically. Frequent media clock updates write a small
/// checkpoint keyed to the revision that owns the active occurrence.
@MainActor
final class PlaybackArchive {
  enum WriteKind: Sendable {
    case snapshot
    case checkpoint
  }

  private struct Snapshot: Codable {
    let version: Int
    let revision: UUID
    let state: PlaybackState
  }

  private struct Checkpoint: Codable {
    let revision: UUID
    let context: PlaybackContextID
    let occurrence: String
    let position: Double
    let duration: Double?
    let date: Date
  }

  private let writer: Writer

  init(directory: URL) {
    writer = Writer(directory: directory)
  }

  func load() async throws -> PlaybackState {
    try await withCheckedThrowingContinuation { continuation in
      writer.queue.async { [writer] in
        continuation.resume(with: Result { try writer.load() })
      }
    }
  }

  func enqueue(
    _ state: PlaybackState, as kind: WriteKind,
    completion: @escaping @MainActor @Sendable (Result<Void, Error>) -> Void
  ) {
    writer.queue.async { [writer] in
      let result = Result { try writer.write(state, as: kind) }
      DispatchQueue.main.async { completion(result) }
    }
  }

  func flush() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      writer.queue.async {
        DispatchQueue.main.async { continuation.resume() }
      }
    }
  }

  // All mutable storage is confined to this writer's serial queue.
  private final class Writer: @unchecked Sendable {
    let queue = DispatchQueue(label: "Podvelin.PlaybackArchive", qos: .utility)

    private let directory: URL
    private var revision: UUID?
    private var needsSnapshot = false
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(directory: URL) {
      self.directory = directory
    }

    func load() throws -> PlaybackState {
      dispatchPrecondition(condition: .onQueue(queue))
      let data: Data
      do {
        data = try Data(contentsOf: snapshotURL)
      } catch CocoaError.fileReadNoSuchFile {
        revision = nil
        needsSnapshot = false
        return PlaybackState()
      }
      let snapshot = try decoder.decode(Snapshot.self, from: data)
      guard snapshot.version == 1 else { throw CocoaError(.fileReadUnknown) }
      revision = snapshot.revision
      needsSnapshot = false
      var state = snapshot.state
      if let data = try? Data(contentsOf: checkpointURL),
        let checkpoint = try? decoder.decode(Checkpoint.self, from: data),
        checkpoint.revision == revision, checkpoint.context == state.active,
        checkpoint.occurrence == state.current?.current?.id
      {
        _ = state.checkpoint(
          checkpoint.position, duration: checkpoint.duration, at: checkpoint.date)
      }
      state.recoverEpisodeProgress()
      return state
    }

    func write(_ state: PlaybackState, as kind: WriteKind) throws {
      dispatchPrecondition(condition: .onQueue(queue))
      switch kind {
      case .snapshot:
        try saveSnapshot(state)
      case .checkpoint:
        if let revision, !needsSnapshot {
          try saveCheckpoint(state, revision: revision)
        } else {
          try saveSnapshot(state)
        }
      }
    }

    private func saveSnapshot(_ state: PlaybackState) throws {
      needsSnapshot = true
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let next = UUID()
      let snapshot = Snapshot(version: 1, revision: next, state: state)
      try encoder.encode(snapshot).write(to: snapshotURL, options: .atomic)
      revision = next
      needsSnapshot = false
    }

    private func saveCheckpoint(_ state: PlaybackState, revision: UUID) throws {
      guard let context = state.active, let progress = state.current, let entry = progress.current
      else { return }
      let checkpoint = Checkpoint(
        revision: revision,
        context: context,
        occurrence: entry.id,
        position: progress.position,
        duration: state.history[entry.episodeID]?.latestProgress?.duration,
        date: progress.updatedAt
      )
      try encoder.encode(checkpoint).write(to: checkpointURL, options: .atomic)
    }

    private var snapshotURL: URL { directory.appending(path: "state.json") }
    private var checkpointURL: URL { directory.appending(path: "checkpoint.json") }
  }
}
