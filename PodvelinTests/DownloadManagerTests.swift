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

  /// Connecting the background sessions would deliver the durable store's finished transfers
  /// to a store with no record of them, so a temporary store starts none.
  @Test func temporaryStoreStartsNoTransfers() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episode = Episode(Fixtures.episode("e1", published: .now), show: show)
    context.insert(episode)
    let downloads = DownloadManager(
      context: context, directory: URL.temporaryDirectory.appending(path: UUID().uuidString),
      ownsFiles: false)

    #expect(throws: DownloadError.libraryUnavailable) {
      try downloads.start(episode, pinned: nil)
    }
    #expect(episode.download == nil)
  }

  /// A transfer can finish after cleanup lists the files and before it reads the records.
  /// Its file stays; a file nothing records is removed.
  @Test func cleanupKeepsAFileRecordedAfterTheListing() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let media = directory.appending(path: "Media", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episode = Episode(Fixtures.episode("e1", published: .now), show: show)
    context.insert(episode)
    let download = Download(episode: episode, isAutomatic: false)
    context.insert(download)
    try context.save()
    let downloads = DownloadManager(context: context, directory: directory)
    let staged = media.appending(path: "\(download.id.uuidString).mp3")
    let orphan = media.appending(path: "orphan.mp3")
    for file in [staged, orphan] { try Data("audio".utf8).write(to: file) }

    let listed = try FileManager.default.contentsOfDirectory(
      at: media, includingPropertiesForKeys: nil)
    download.file = .media(staged.lastPathComponent)
    try context.save()
    await downloads.removeFiles(notReferencedAmong: listed)

    #expect(FileManager.default.fileExists(atPath: staged.path))
    #expect(!FileManager.default.fileExists(atPath: orphan.path))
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
