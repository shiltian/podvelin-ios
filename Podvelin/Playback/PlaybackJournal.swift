import Foundation

/// The position recorded every few seconds while playing, in a small file of its own, written
/// off the main thread. In the store it would rewrite the playing show's whole queue each time,
/// and have whatever is on screen check for changes. If the app ends while playing, the queue
/// takes the position from here at the next launch.
final class PlaybackJournal: Sendable {
  struct Entry: Codable, Equatable, Sendable {
    /// The key of the context that played.
    let context: String
    let checkpoint: PlaybackCheckpoint
  }

  static let standard = PlaybackJournal(
    at: URL.applicationSupportDirectory.appending(path: "Podvelin/Playback.json"))

  private let url: URL
  private let queue = DispatchQueue(label: AppIdentifier.scoped("playback-journal"), qos: .utility)

  init(at url: URL) {
    self.url = url
  }

  /// What was last recorded, after any recording still being written.
  func read() -> Entry? {
    queue.sync {
      (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Entry.self, from: $0) }
    }
  }

  func record(_ entry: Entry) {
    queue.async { [url] in
      guard let data = try? JSONEncoder().encode(entry) else { return }
      try? data.write(to: url, options: .atomic)
    }
  }
}
