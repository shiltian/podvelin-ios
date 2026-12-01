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

extension DownloadManagerTests {
  /// Only removing a download yourself keeps automation from downloading the episode again.
  @Test func ruleCleanupKeepsEpisodesEligibleAndRemovalDoesNot() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let pruned = Episode(Fixtures.episode("pruned", published: .now), show: show)
    let removed = Episode(Fixtures.episode("removed", published: .now), show: show)
    for episode in [pruned, removed] {
      context.insert(episode)
      let download = Download(episode: episode, isAutomatic: true)
      download.status = .available
      context.insert(download)
    }
    try context.save()
    let downloads = DownloadManager(
      context: context, directory: URL.temporaryDirectory.appending(path: UUID().uuidString))

    try downloads.pruneAutomatic(pinned: nil) { $0.episode?.id == "pruned" }
    try downloads.remove(try #require(removed.download), pinned: nil)

    #expect(pruned.download == nil)
    #expect(downloads.canStartAutomatically(pruned, at: .now))
    #expect(removed.download == nil)
    #expect(!downloads.canStartAutomatically(removed, at: .now))
  }
}
