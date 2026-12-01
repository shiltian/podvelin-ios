import Foundation
import Testing

@testable import Podvelin

@MainActor
struct DownloadManagerTests {
  /// A temporary store has none of the durable records, so its session must not treat the
  /// downloaded files as orphans.
  @Test func temporaryStoreKeepsFilesItHasNoRecordOf() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let media = directory.appending(path: "Media", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = media.appending(path: "episode.mp3")
    try Data("audio".utf8).write(to: file)

    let container = try PodvelinStore.makeContainer(inMemory: true)
    let downloads = DownloadManager(
      context: container.mainContext, directory: directory, ownsFiles: false)
    await downloads.reconcile()

    #expect(FileManager.default.fileExists(atPath: file.path))
  }
}
