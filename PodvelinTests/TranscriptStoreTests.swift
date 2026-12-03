import Foundation
import Testing

@testable import Podvelin

struct TranscriptStoreTests {
  /// Deleting a transcript made on this iPhone removes the copies made for every edition of
  /// the episode's media, so none comes back in its place.
  @Test func deletingADeviceTranscriptRemovesEveryCopy() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TranscriptStore(directory: root, cache: root.appending(path: "Cache"))
    let episode = Fixtures.episode("e1", published: .now)
    let copies = root.appending(path: "Device/" + PodcastURL.digest(episode.id))
    try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
    for name in ["current.json", "earlier.json"] {
      try Data("{}".utf8).write(to: copies.appending(path: name))
    }
    #expect(await store.hasDeviceCopy(for: episode))

    try await store.removeDeviceCopy(for: episode)
    #expect(await !store.hasDeviceCopy(for: episode))
  }
}
