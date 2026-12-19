import Foundation
import SwiftData
import Testing

@testable import Podvelin

@MainActor
struct DownloadManagerTests {
  /// Downloaded media can be downloaded again, so backups leave it out.
  @Test func downloadDirectoriesStayOutOfBackups() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let media = directory.appending(path: "Media", directoryHint: .isDirectory)
    try media.createDirectoryExcludedFromBackup()
    try media.createDirectoryExcludedFromBackup()
    #expect(
      try media.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
  }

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
  /// When the library can't be saved, Remove keeps the file its record still points to, and
  /// Start leaves nothing behind, so either can be tried again.
  @Test func failedSavesLeaveDownloadsAsTheyWere() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let media = directory.appending(path: "Media", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Podvelin.store")
    let file = media.appending(path: "e1.mp3")
    try Data("audio".utf8).write(to: file)
    do {
      let context = ModelContext(try PodvelinStore.makeContainer(at: url))
      let show = Show(Fixtures.show)
      context.insert(show)
      let downloaded = Episode(Fixtures.episode("e1", published: .now), show: show)
      context.insert(downloaded)
      context.insert(Episode(Fixtures.episode("e2", published: .now), show: show))
      let download = Download(episode: downloaded, isAutomatic: false)
      download.status = .available
      download.file = .media(file.lastPathComponent)
      context.insert(download)
      try context.save()
    }

    let schema = PodvelinStore.schema
    let readOnly = try ModelContainer(
      for: schema, configurations: ModelConfiguration(schema: schema, url: url, allowsSave: false))
    let context = readOnly.mainContext
    let episodes = Dictionary(
      uniqueKeysWithValues: try context.fetch(FetchDescriptor<Episode>()).map { ($0.id, $0) })
    let downloaded = try #require(episodes["e1"])
    let other = try #require(episodes["e2"])
    let downloads = DownloadManager(context: context, directory: directory)

    #expect(throws: DownloadError.couldNotSave) {
      try downloads.remove(try #require(downloaded.download), pinned: nil)
    }
    try await Task.sleep(for: .milliseconds(200))
    #expect(FileManager.default.fileExists(atPath: file.path))
    #expect(downloaded.download?.status == .available)

    for _ in 0..<2 {
      #expect(throws: DownloadError.couldNotSave) { try downloads.start(other, pinned: nil) }
      #expect(other.download == nil)
    }

    let show = try #require(downloaded.show)
    #expect(throws: DownloadError.couldNotSave) {
      try downloads.removeDownloads(for: show, planned: [other], pinned: nil)
    }
    #expect(downloaded.download?.status == .available)
    #expect(!downloaded.skipsAutomaticDownload && !other.skipsAutomaticDownload)
  }

  /// Removing a show's downloads keeps the one playing, and keeps automation from downloading the
  /// episodes it planned to, even when there's nothing else to remove.
  @Test func removingAShowsDownloadsSkipsPlannedEpisodes() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let show = Show(Fixtures.show)
    context.insert(show)
    let playing = Episode(Fixtures.episode("playing", published: .now), show: show)
    let planned = Episode(Fixtures.episode("planned", published: .now), show: show)
    for episode in [playing, planned] { context.insert(episode) }
    let download = Download(episode: playing, isAutomatic: false)
    download.status = .available
    download.file = .media("playing.mp3")
    context.insert(download)
    try context.save()
    let downloads = DownloadManager(context: context, directory: directory)

    try downloads.removeDownloads(
      for: show, planned: [planned], pinned: try #require(downloads.localURL(for: playing)))

    #expect(playing.download?.status == .available)
    #expect(!downloads.canStartAutomatically(planned, at: .now))
    #expect(!context.hasChanges)
  }

  /// Removing a show's downloads, from its page or its row in Library, leaves other shows'
  /// downloads and the one playing.
  @Test func removingAShowsDownloadsLeavesOtherShows() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    let other = Show(
      PodcastShow(
        id: "other", title: "Other Show", author: "", summary: "",
        feedURL: URL(string: "https://example.com/other.xml")!, artworkURL: nil))
    context.insert(show)
    context.insert(other)
    let playing = Episode(Fixtures.episode("playing", published: .now), show: show)
    let removed = Episode(Fixtures.episode("removed", published: .now), show: show)
    let kept = Episode(Fixtures.episode("kept", published: .now), show: other)
    for episode in [playing, removed, kept] {
      context.insert(episode)
      let download = Download(episode: episode, isAutomatic: false)
      download.status = .available
      download.file = .media("\(episode.id).mp3")
      context.insert(download)
    }
    try context.save()
    let downloads = DownloadManager(
      context: context, directory: URL.temporaryDirectory.appending(path: UUID().uuidString))

    try downloads.removeDownloads(
      for: show, planned: [], pinned: try #require(downloads.localURL(for: playing)))

    #expect(removed.download == nil)
    #expect(playing.download?.status == .available)
    #expect(kept.download?.status == .available)
    #expect(!kept.skipsAutomaticDownload)
  }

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
