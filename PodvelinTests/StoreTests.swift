import CoreData
import Foundation
import SQLite3
import SwiftData
import Synchronization
import Testing

@testable import Podvelin

@MainActor
struct StoreTests {
  private func episode(_ id: String, in show: Show, context: ModelContext) -> Episode {
    let episode = Episode(Fixtures.episode(id, published: .now), show: show)
    context.insert(episode)
    return episode
  }

  @Test func roundTripsEveryStoredValueType() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = ModelContext(container)
    let show = Show(Fixtures.show)
    show.displayOrder = .oldest
    show.chosenEpisodeFilter = .unplayed
    show.automaticDownloads = AutomaticDownloadRule(policy: .latestTwo, enabledAt: .distantPast)
    context.insert(show)
    let metadata = Fixtures.episode("e1", published: .now)
    let episode = Episode(
      PodcastEpisode(
        id: metadata.id, showID: metadata.showID, showTitle: metadata.showTitle,
        title: metadata.title, summary: "", audioURL: metadata.audioURL, artworkURL: nil,
        publishedAt: metadata.publishedAt, duration: 60,
        transcriptSources: [
          EpisodeTranscriptSource(
            url: URL(string: "https://example.com/t.vtt")!, mediaType: "text/vtt", language: "en")
        ], season: 2, episodeNumber: 5, kind: .bonus), show: show)
    context.insert(episode)
    let download = Download(episode: episode, isAutomatic: true)
    download.file = .stream("Library/a.movpkg")
    download.status = .failed
    context.insert(download)
    var playback = try #require(
      ContextPlayback(
        entries: [
          PlaybackReference(id: "e1", episodeID: "e1"),
          PlaybackReference(id: "e2", episodeID: "e2"),
        ], startingAt: "e1", position: 12, now: .now))
    playback.omitted = ["e3"]
    context.insert(PlaybackContextRecord(context: .show(show.id), state: playback))
    try context.save()

    let fresh = ModelContext(container)
    let storedShow = try #require(try fresh.fetch(FetchDescriptor<Show>()).first)
    #expect(storedShow.displayOrder == .oldest)
    #expect(storedShow.chosenEpisodeFilter == .unplayed)
    #expect(storedShow.automaticDownloads?.policy == .latestTwo)
    let storedEpisode = try #require(fresh.first(Episode.stored(of: storedShow.id)))
    #expect(storedEpisode.transcriptSources.first?.language == "en")
    #expect(storedEpisode.season == 2 && storedEpisode.episodeNumber == 5)
    #expect(storedEpisode.kind == .bonus)
    #expect(storedEpisode.download?.file == .stream("Library/a.movpkg"))
    #expect(storedEpisode.download?.status == .failed)
    let record = try #require(try fresh.fetch(FetchDescriptor<PlaybackContextRecord>()).first)
    #expect(PlaybackContextID(key: record.key) == .show(show.id))
    #expect(record.state.upcoming.map(\.episodeID) == ["e2"])
    #expect(record.state.omitted == ["e3"])
  }

  @Test func contextsKeepIndependentPositionsAndShareEpisodeProgress() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episodes = (1...3).map { episode("e\($0)", in: show, context: context) }
    let entries = episodes.map { PlaybackEntry(episode: $0) }
    let queue = PlaybackQueue(context: context)
    let playlist = UUID()

    queue.start(.show(show.id), entries: entries, startingAt: "e2", position: 0)
    queue.checkpoint(1_422, duration: 3_600)
    queue.start(.playlist(playlist), entries: entries, startingAt: "e2", position: 0)
    queue.checkpoint(495, duration: 3_600)
    try queue.save()

    let reopened = PlaybackQueue(context: ModelContext(container))
    #expect(reopened.activeContext == .playlist(playlist))
    #expect(reopened.resumePoint(for: .show(show.id))?.position == 1_422)
    #expect(reopened.resumePoint(for: .playlist(playlist))?.position == 495)
    #expect(reopened.current?.episode.progress == 495)
    #expect(reopened.items.map(\.entry.episode.id) == ["e3"])
  }

  /// Steady listening saves only the episode's progress, so whatever shows the queue isn't
  /// rebuilt every few seconds. A relaunch still resumes from the latest position.
  @Test func steadyListeningLeavesTheQueueAloneAndCatchesUpOnLaunch() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let entries = (1...3).map {
      PlaybackEntry(episode: episode("e\($0)", in: show, context: context))
    }
    let journal = Fixtures.journal()
    let queue = PlaybackQueue(context: context, journal: journal)
    let started = Date(timeIntervalSinceReferenceDate: 0)
    queue.start(.show(show.id), entries: entries, startingAt: "e1", position: 0, now: started)
    queue.checkpoint(10, duration: nil, now: started)

    let queueChanged = Mutex(false)
    withObservationTracking {
      _ = queue.items
    } onChange: {
      queueChanged.withLock { $0 = true }
    }
    queue.recordProgress(70, duration: nil, now: started.addingTimeInterval(60))
    #expect(!queueChanged.withLock { $0 })
    #expect(queue.resumePoint(for: .show(show.id))?.position == 10)
    try queue.save()

    let reopened = PlaybackQueue(context: ModelContext(container), journal: journal)
    #expect(reopened.resumePoint(for: .show(show.id))?.position == 70)
    #expect(reopened.items(limit: 1).map(\.entry.episode.id) == ["e2"])
  }

  /// Saving a place that hasn't moved, as when the app leaves the screen, leaves the
  /// episode's history and the context's recency alone.
  @Test func unmovedPlaceRecordsNothing() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let entries = (1...2).map {
      PlaybackEntry(episode: episode("e\($0)", in: show, context: context))
    }
    let queue = PlaybackQueue(context: context)
    let started = Date(timeIntervalSinceReferenceDate: 0)
    queue.start(.show(show.id), entries: entries, startingAt: "e1", position: 0, now: started)
    queue.checkpoint(0, duration: nil, now: started.addingTimeInterval(60))
    #expect(queue.current?.episode.lastListenedAt == nil)

    queue.recordProgress(30, duration: nil, now: started.addingTimeInterval(90))
    queue.checkpoint(30, duration: nil, now: started.addingTimeInterval(95))
    #expect(queue.current?.episode.lastListenedAt == started.addingTimeInterval(95))
    queue.checkpoint(30, duration: nil, now: started.addingTimeInterval(200))
    #expect(queue.resumePoint(for: .show(show.id))?.updatedAt == started.addingTimeInterval(95))

    // The next episode starts after the first finishes without a pause.
    queue.recordProgress(50, duration: nil, now: started.addingTimeInterval(250))
    #expect(queue.advance(now: started.addingTimeInterval(300)))
    queue.checkpoint(0, duration: nil, now: started.addingTimeInterval(400))
    #expect(queue.current?.episode.lastListenedAt == nil)
  }

  /// Unfollowed shows opened long ago leave the catalog unless they have settings of their
  /// own or an episode in use. A show just stored, as an episode search stores the shows of
  /// its results, counts as just opened.
  @Test func pruningKeepsShowsWithTheirOwnSettings() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    func show(_ id: String, openedDaysAgo days: Double) -> Show {
      let show = Show(
        PodcastShow(
          id: id, title: id, author: "", summary: "",
          feedURL: URL(string: "https://example.com/\(id).xml")!, artworkURL: nil))
      show.lastOpenedAt = Fixtures.date(daysAgo: days)
      context.insert(show)
      return show
    }
    for index in 0..<95 { _ = show("recent\(index)", openedDaysAgo: 1) }
    let configured = show("configured", openedDaysAgo: 30)
    configured.playbackRate = 1.5
    let used = show("used", openedDaysAgo: 30)
    episode("saved", in: used, context: context).savedAt = .now
    _ = show("stale", openedDaysAgo: 30)
    try context.save()
    let catalog = CatalogStore(context: context)
    let searched = PodcastFeed(
      show: Fixtures.show, episodes: [Fixtures.episode("e1", published: .now)])
    #expect(try await catalog.apply(await update(searched, reading: container)) == nil)

    try await catalog.prune()
    let remaining = Set(try context.fetch(FetchDescriptor<Show>()).map(\.id))
    #expect(remaining.isSuperset(of: ["configured", "used", Fixtures.show.id]))
    #expect(!remaining.contains("stale"))
    #expect(remaining.count == 98)
  }

  /// A filter you chose, All Episodes too, keeps an unfollowed show through cleanup, so following
  /// it again after a relaunch lists what you chose. A show with no filter chosen still leaves,
  /// and once followed again lists its unplayed episodes, as newly followed shows do.
  @Test func pruningKeepsChosenEpisodeFilters() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Podvelin.store")
    let preferences = AppPreferences(
      defaults: UserDefaults(suiteName: "PodvelinTests.\(UUID().uuidString)")!)
    func metadata(_ id: String) -> PodcastShow {
      PodcastShow(
        id: id, title: id, author: "", summary: "",
        feedURL: URL(string: "https://example.com/\(id).xml")!, artworkURL: nil)
    }
    let chosen = Dictionary(uniqueKeysWithValues: EpisodeFilter.allCases.map { ($0.rawValue, $0) })
    let ids = Array(chosen.keys) + ["unfiltered"]
    do {
      let container = try PodvelinStore.makeContainer(at: url)
      let context = container.mainContext
      let library = Library(context: context, preferences: preferences)
      let catalog = CatalogStore(context: context)
      for id in ids {
        let show = try #require(context.first(Show.withID(catalog.open(metadata(id)))))
        _ = episode("\(id)-e1", in: show, context: context)
        try library.toggleFollow(show)
        if let filter = chosen[id] { try library.setEpisodeFilter(filter, for: show) }
        try library.toggleFollow(show)
        show.lastOpenedAt = Fixtures.date(daysAgo: 30)
      }
      for index in 0..<96 { _ = try catalog.open(metadata("recent\(index)")) }
      try context.save()

      try await catalog.prune()
      let remaining = Set(try context.fetch(FetchDescriptor<Show>()).map(\.id))
      #expect(remaining.isSuperset(of: chosen.keys))
      #expect(!remaining.contains("unfiltered"))
    }

    let container = try PodvelinStore.makeContainer(at: url)
    let context = container.mainContext
    let library = Library(context: context, preferences: preferences)
    let catalog = CatalogStore(context: context)
    for id in ids {
      let show = try #require(context.first(Show.withID(catalog.open(metadata(id)))))
      try library.toggleFollow(show)
      #expect(library.episodeFilter(for: show) == (chosen[id] ?? .unplayed), "\(id)")
    }
  }

  /// Unsaving an episode, as Saved's Unsave button does, keeps its download and where you were.
  @Test func unsavingKeepsTheDownloadAndProgress() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let library = Library(
      context: context,
      preferences: AppPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!))
    let show = Show(Fixtures.show)
    context.insert(show)
    let saved = episode("saved", in: show, context: context)
    let download = Download(episode: saved, isAutomatic: false)
    download.status = .available
    download.file = .media("saved.mp3")
    context.insert(download)
    saved.recordProgress(600, duration: 3_600, at: .now)
    try library.toggleSave(saved)
    #expect(saved.isSaved)

    try library.toggleSave(saved)

    #expect(!saved.isSaved)
    #expect(saved.download?.status == .available)
    #expect(saved.progress == 600)
    #expect(!saved.skipsAutomaticDownload)
    #expect(try context.fetch(LibraryQuery.savedEpisodes).isEmpty)
  }

  /// Steady listening writes the episode, which lists of episodes observe, only on its first
  /// periodic save. A relaunch applies the later checkpoints to the episode too.
  @Test func steadyListeningWritesTheEpisodeOnce() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let entry = PlaybackEntry(episode: episode("e1", in: show, context: context))
    let journal = Fixtures.journal()
    let queue = PlaybackQueue(context: context, journal: journal)
    let started = Date(timeIntervalSinceReferenceDate: 0)
    queue.start(.show(show.id), entries: [entry], startingAt: "e1", position: 0, now: started)
    queue.checkpoint(0, duration: nil, now: started)
    queue.recordProgress(5, duration: nil, now: started.addingTimeInterval(5))
    let playing = try #require(queue.current?.episode)
    try queue.save()
    #expect(playing.progress == 5)

    let episodeChanged = Mutex(false)
    withObservationTracking {
      _ = (playing.progress, playing.lastListenedAt)
    } onChange: {
      episodeChanged.withLock { $0 = true }
    }
    queue.recordProgress(10, duration: nil, now: started.addingTimeInterval(10))
    #expect(!episodeChanged.withLock { $0 })
    #expect(!context.hasChanges)

    let reopened = ModelContext(container)
    _ = PlaybackQueue(context: reopened, journal: journal)
    let restored = try #require(try reopened.fetch(FetchDescriptor<Episode>()).first)
    #expect(restored.progress == 10)
    #expect(restored.lastListenedAt == started.addingTimeInterval(10))
  }

  /// After a relaunch a context resumes from its own last checkpoint, whatever happened to
  /// the episode's progress: a replay of a played episode keeps its position, and marking the
  /// episode played and unplayed leaves the place alone.
  @Test func relaunchResumesEachContextFromItsOwnCheckpoint() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let entries = (1...2).map {
      PlaybackEntry(episode: episode("e\($0)", in: show, context: context))
    }
    let place = PlaybackContextID.show(show.id)
    let start = Date(timeIntervalSinceReferenceDate: 0)
    func minutes(_ count: Double) -> Date { start.addingTimeInterval(count * 60) }
    let journal = Fixtures.journal()
    let queue = PlaybackQueue(context: context, journal: journal)
    queue.start(place, entries: entries, startingAt: "e1", position: 0, now: start)
    let replayed = try #require(queue.current?.episode)
    replayed.finish(at: start)
    queue.checkpoint(120, duration: nil, now: minutes(1))
    queue.recordProgress(540, duration: nil, now: minutes(8))
    try queue.save()

    let reopened = PlaybackQueue(context: ModelContext(container), journal: journal)
    #expect(reopened.resumePoint(for: place)?.position == 540)

    reopened.checkpoint(540, duration: nil, now: minutes(9))
    let marked = try #require(reopened.current?.episode)
    marked.setPlayed(true, at: minutes(10), addingToHistory: true)
    marked.setPlayed(false, at: minutes(11), addingToHistory: true)
    try reopened.save()
    let again = PlaybackQueue(context: ModelContext(container), journal: journal)
    #expect(again.resumePoint(for: place)?.position == 540)
  }

  /// An episode you never listened to stays out of your history when you mark it unplayed, as
  /// after marking its whole show played.
  @Test func markingUnplayedKeepsAnEpisodeOutOfHistory() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episode = episode("e1", in: show, context: context)
    episode.setPlayed(true, at: .now, addingToHistory: false)
    episode.setPlayed(false, at: .now, addingToHistory: true)
    #expect(!episode.isPlayed)
    #expect(episode.lastListenedAt == nil)

    let listened = Fixtures.date(daysAgo: 30)
    episode.finish(at: listened)
    episode.setPlayed(false, at: .now, addingToHistory: true)
    #expect(episode.lastListenedAt == listened)
  }

  /// Versions before the journal kept the position of steady listening with the context.
  @Test func relaunchResumesFromAnEarlierVersionsCheckpoint() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let entry = PlaybackEntry(episode: episode("e1", in: show, context: context))
    let started = Date(timeIntervalSinceReferenceDate: 0)
    let queue = PlaybackQueue(context: context)
    queue.start(.show(show.id), entries: [entry], startingAt: "e1", position: 0, now: started)
    queue.active?.checkpoint = PlaybackCheckpoint(
      entryID: "e1", position: 70, recordedAt: started.addingTimeInterval(70))
    try queue.save()

    let reopened = PlaybackQueue(
      context: ModelContext(container), journal: Fixtures.journal())
    #expect(reopened.resumePoint(for: .show(show.id))?.position == 70)
    #expect(reopened.active?.checkpoint == nil)
  }

  /// A context with nothing to come back to isn't kept: an episode that played on its own,
  /// which keeps its place itself, and a show that played to its end.
  @Test func queueKeepsOnlyContextsToComeBackTo() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episodes = (1...4).map { episode("e\($0)", in: show, context: context) }
    let queue = PlaybackQueue(context: context)
    let playlist = PlaybackContextID.playlist(UUID())
    queue.start(episodes[0])
    queue.checkpoint(60, duration: nil)
    queue.start(playlist, entries: [PlaybackEntry(episode: episodes[1])], startingAt: "e2")
    #expect(queue.advance())
    queue.start(
      .show(show.id), entries: episodes.map { PlaybackEntry(episode: $0) }, startingAt: "e3")
    queue.checkpoint(30, duration: nil)
    try queue.save()
    #expect(queue.records.map(\.key) == [PlaybackContextID.show(show.id).key])
    #expect(queue.continuations.map(\.episode.id) == ["e3", "e1"])

    // While a queued episode plays, the show goes on after it.
    #expect(queue.enqueue(episodes[0], first: true))
    #expect(queue.advance())
    try queue.save()
    #expect(queue.activeContext == .episode("e1"))
    #expect(queue.next?.episode.id == "e4")
    #expect(queue.advance())
    try queue.save()
    #expect(queue.records.map(\.key) == [PlaybackContextID.show(show.id).key])
    #expect(try ModelContext(container).fetchCount(FetchDescriptor<PlaybackContextRecord>()) == 1)
  }

  /// What plays next is what moving on plays, where it starts there: Up Next, then the context
  /// past episodes marked played, and nothing after the last.
  @Test func nextIsWhatMovingOnPlays() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    show.followedAt = .now
    context.insert(show)
    let episodes = (1...5).map { episode("e\($0)", in: show, context: context) }
    let queue = PlaybackQueue(context: context)
    #expect(queue.next == nil)
    queue.start(
      .show(show.id), entries: episodes.prefix(4).map { PlaybackEntry(episode: $0) },
      startingAt: "e1")
    #expect(queue.enqueue(episodes[4], first: true))
    episodes[4].recordProgress(40, duration: nil, at: .now)
    episodes[1].setPlayed(true, at: .now, addingToHistory: false)
    episodes[2].recordProgress(90, duration: nil, at: .now)

    var played: [String] = []
    while let next = queue.next {
      try #require(played.count < 5)
      #expect(queue.advance())
      #expect(queue.current?.episode.id == next.episode.id)
      #expect(queue.active?.state.position == next.position)
      played.append("\(next.episode.id)@\(Int(next.position))")
    }
    #expect(played == ["e5@40", "e3@90", "e4@0"])
    #expect(queue.advance())
    #expect(queue.current == nil)
  }

  /// Continue Playing's first entries are those of the whole list.
  @Test func continuePlayingCanBeCutShort() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episodes = (1...6).map { episode("e\($0)", in: show, context: context) }
    let queue = PlaybackQueue(context: context)
    queue.start(
      .show(show.id), entries: episodes.map { PlaybackEntry(episode: $0) }, startingAt: "e1",
      position: 0, now: .distantPast)
    queue.checkpoint(30, duration: nil, now: Fixtures.date(daysAgo: 4))
    for (index, episode) in episodes.dropFirst().enumerated() {
      episode.recordProgress(90, duration: nil, at: Fixtures.date(daysAgo: Double(index)))
    }
    let all = queue.continuations.map(\.id)
    #expect(all.count == 6)
    for limit in 0...7 {
      #expect(queue.continuations(limit: limit).map(\.id) == Array(all.prefix(limit)))
    }
  }

  /// A library over a stored episode that can't be saved to.
  private func readOnlyLibrary(in directory: URL) throws -> (ModelContainer, Library, Episode) {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appending(path: "Podvelin.store")
    do {
      let context = ModelContext(try PodvelinStore.makeContainer(at: url))
      let show = Show(Fixtures.show)
      context.insert(show)
      _ = episode("e1", in: show, context: context)
      try context.save()
    }
    let schema = PodvelinStore.schema
    let readOnly = try ModelContainer(
      for: schema, configurations: ModelConfiguration(schema: schema, url: url, allowsSave: false))
    let context = readOnly.mainContext
    let stored = try #require(try context.fetch(FetchDescriptor<Episode>()).first)
    let library = Library(
      context: context,
      preferences: AppPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!))
    return (readOnly, library, stored)
  }

  /// A change the store can't save is undone, so the library shows what's stored and trying
  /// again makes the same change.
  @Test func failedLibrarySavesUndoTheChange() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let (container, library, stored) = try readOnlyLibrary(in: directory)
    defer { withExtendedLifetime(container) {} }

    for _ in 0..<2 {
      #expect(throws: LibraryError.couldNotSave) { try library.toggleSave(stored) }
      #expect(!stored.isSaved)
    }
    #expect(throws: LibraryError.couldNotSave) {
      try library.setPlayed(true, for: [stored], addingToHistory: true)
    }
    #expect(!stored.isPlayed && stored.lastListenedAt == nil)
  }

  /// Undoing a library change that can't be saved leaves the changes made before it, such as
  /// a feed refresh's between batches, for a later save.
  @Test func failedLibrarySavesKeepEarlierChanges() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let (container, library, stored) = try readOnlyLibrary(in: directory)
    defer { withExtendedLifetime(container) {} }
    stored.measuredDuration = 42

    #expect(throws: LibraryError.couldNotSave) { try library.toggleSave(stored) }
    #expect(!stored.isSaved)
    #expect(stored.measuredDuration == 42)
  }

  /// Each released schema keeps the shape stores were saved with. A change to a type they
  /// share, such as a stored Codable value, belongs in a new version instead.
  @Test func releasedSchemasKeepTheirShape() throws {
    func checksum(_ version: any VersionedSchema.Type) throws -> String {
      try #require(
        NSManagedObjectModel.makeManagedObjectModel(for: Schema(versionedSchema: version))
      ).versionChecksum
    }
    #expect(try checksum(PodvelinSchemaV1.self) == "JQrVbWZ+AZzJSBoCLXdwchSi1kyjOVth/WvD2CzD9Xw=")
    #expect(try checksum(PodvelinSchemaV2.self) == "6Ky/82CrlUGxykeM8CN2MCdh8CwMRzPLPqlR5PlpRsU=")
    #expect(try checksum(PodvelinSchemaV3.self) == "1LDER/09Sq3WK47cv3yTU+EgsqJwcYVYqHFD9dQ4YX4=")
    #expect(try checksum(PodvelinSchemaV4.self) == "+Cs62vxx0wzvdHAAZj6deO0jROD57mRcV/Sds+++UDk=")
    #expect(try checksum(PodvelinSchemaV5.self) == "Ky+W6ZGuQfsDHZG3EsTYd/bqmgYycKUKhIGMh40iUnU=")
    #expect(try checksum(PodvelinSchemaV6.self) == "d6WCKu+xHylLgftl+Y/A4t/IDcKlA7RXulYoK5evK5k=")
    #expect(try checksum(PodvelinSchemaV7.self) == "klhIubBl3hwUbb+mcbUM4bwpn9shbey0khUOljQgvtc=")
    #expect(try checksum(PodvelinSchemaV8.self) == "pw92MJTh9sm4Bv/4UC73EMkzInIJsevK+5lznNGRhc4=")
    #expect(try checksum(PodvelinSchemaV9.self) == "fdFfNUd3k8ayVC5zUUCUPsADsR02Uw7wH/9AavmeLpU=")
    #expect(try checksum(PodvelinSchemaV10.self) == "sfhw1dgocHwPnxyK3wsjNWRYfKeFdmA/AnPD64gGCFU=")
  }

  /// A store saved before the show index takes it on, so a show's newest episodes are read
  /// from the index. Indexes aren't part of a model's version, so without its mark the store
  /// would open without building it.
  @Test func storeFromThePreviousSchemaGetsTheShowIndex() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Podvelin.store")
    do {
      let schema = Schema(versionedSchema: PodvelinSchemaV3.self)
      let previous = try ModelContainer(
        for: schema, configurations: ModelConfiguration(schema: schema, url: url))
      let context = ModelContext(previous)
      let show = PodvelinSchemaV3.Show(Fixtures.show)
      context.insert(show)
      context.insert(PodvelinSchemaV3.Episode(Fixtures.episode("e1", published: .now), show: show))
      try context.save()
    }

    let container = try PodvelinStore.makeContainer(at: url)
    #expect(try ModelContext(container).fetchCount(Episode.listed(in: Fixtures.show.id)) == 1)
    let showIndex = [
      "ZSHOW", "ZISLISTEDINFEED", "ZPUBLISHEDAT", "ZSEASON", "ZEPISODENUMBER", "ZID",
    ]
    #expect(try indexedColumns(of: "ZEPISODE", in: url).contains(showIndex))
  }

  /// A store saved before episodes could leave Continue Playing opens with your positions and
  /// filters as they were, and nothing removed.
  @Test func storeFromThePreviousSchemaKeepsPositions() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Podvelin.store")
    do {
      let schema = Schema(versionedSchema: PodvelinSchemaV8.self)
      let previous = try ModelContainer(
        for: schema, configurations: ModelConfiguration(schema: schema, url: url))
      let context = ModelContext(previous)
      let show = PodvelinSchemaV8.Show(Fixtures.show)
      show.followedAt = .now
      show.chosenEpisodeFilter = .downloaded
      context.insert(show)
      let episode = PodvelinSchemaV8.Episode(Fixtures.episode("e1", published: .now), show: show)
      episode.progress = 60
      episode.lastListenedAt = .now
      context.insert(episode)
      let download = PodvelinSchemaV8.Download(episode: episode, isAutomatic: true)
      download.status = .available
      context.insert(download)
      let playlist = PodvelinSchemaV8.Playlist(
        name: "Mix", orders: EpisodeOrders(display: .newest, playback: .oldest))
      context.insert(playlist)
      let item = PodvelinSchemaV8.PlaylistItem(episode: episode, rank: 0)
      context.insert(item)
      item.playlist = playlist
      try context.save()
    }

    let context = ModelContext(try PodvelinStore.makeContainer(at: url))
    let episode = try #require(context.first(Episode.withID("e1")))
    #expect(episode.progress == 60 && !episode.isRemovedFromContinuePlaying)
    #expect(episode.show?.chosenEpisodeFilter == .downloaded && episode.show?.isFollowed == true)
    #expect(episode.isDownloaded && episode.playlistItems.first?.playlist?.name == "Mix")
    #expect(PlaybackQueue(context: context).continuations.map(\.episode.id) == ["e1"])
    let showIndex = [
      "ZSHOW", "ZISLISTEDINFEED", "ZPUBLISHEDAT", "ZSEASON", "ZEPISODENUMBER", "ZID",
    ]
    #expect(try indexedColumns(of: "ZEPISODE", in: url).contains(showIndex))
  }

  /// A store saved before a show's place kept its filter opens with the place, which goes by the
  /// show's filter until it starts again.
  @Test func storeFromThePreviousSchemaKeepsShowsPlaces() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Podvelin.store")
    let place = PlaybackContextID.show(Fixtures.show.id)
    do {
      let schema = Schema(versionedSchema: PodvelinSchemaV9.self)
      let previous = try ModelContainer(
        for: schema, configurations: ModelConfiguration(schema: schema, url: url))
      let context = ModelContext(previous)
      let show = PodvelinSchemaV9.Show(Fixtures.show)
      show.followedAt = .now
      show.chosenEpisodeFilter = .all
      context.insert(show)
      let entries = (1...3).map { number in
        let episode = PodvelinSchemaV9.Episode(
          Fixtures.episode("e\(number)", published: .now), show: show)
        if number == 2 { episode.playedAt = .distantPast }
        context.insert(episode)
        return PlaybackReference(id: "e\(number)", episodeID: "e\(number)")
      }
      let state = try #require(
        ContextPlayback(entries: entries, startingAt: "e1", position: 60, now: .now))
      context.insert(PodvelinSchemaV3.PlaybackContextRecord(context: place, state: state))
      try context.save()
    }

    let context = ModelContext(try PodvelinStore.makeContainer(at: url))
    #expect(context.first(Show.withID(Fixtures.show.id))?.chosenEpisodeFilter == .all)
    let queue = PlaybackQueue(context: context)
    #expect(queue.record(for: place)?.filter == nil)
    #expect(queue.resumePoint(for: place)?.position == 60)
    #expect(queue.resume(place) && queue.advance())
    #expect(queue.current?.episode.id == "e2")
  }

  /// A store saved before shows kept their languages opens with its shows and episodes as they
  /// were, and reads feeds in full again to get the languages.
  @Test func storeFromThePreviousSchemaReadsFeedsAgain() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Podvelin.store")
    let followed = Date(timeIntervalSinceReferenceDate: 0)
    do {
      let schema = Schema(versionedSchema: PodvelinSchemaV4.self)
      let previous = try ModelContainer(
        for: schema, configurations: ModelConfiguration(schema: schema, url: url))
      let context = ModelContext(previous)
      let show = PodvelinSchemaV4.Show(Fixtures.show)
      show.followedAt = followed
      show.gain = 3
      show.etag = "\"v1\""
      context.insert(show)
      let episode = PodvelinSchemaV4.Episode(Fixtures.episode("e1", published: .now), show: show)
      episode.progress = 42
      context.insert(episode)
      try context.save()
    }

    let container = try PodvelinStore.makeContainer(at: url)
    let context = ModelContext(container)
    let show = try #require(try context.fetch(FetchDescriptor<Show>()).first)
    #expect(show.followedAt == followed && show.gain == 3 && show.etag == nil)
    #expect(show.language == nil && show.transcribesAutomatically == nil)
    #expect(show.listedEpisodes.map(\.progress) == [42])
    let indexes = try indexedColumns(of: "ZEPISODE", in: url)
    #expect(indexes.contains { $0.first == "ZSHOW" && $0.count == 6 })
  }

  /// A store saved while shows still referred to their episodes opens with everything as it was,
  /// its validators included, so feeds aren't read in full again.
  @Test func storeFromThePreviousSchemaKeepsItsEpisodes() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Podvelin.store")
    do {
      let schema = Schema(versionedSchema: PodvelinSchemaV5.self)
      let previous = try ModelContainer(
        for: schema, configurations: ModelConfiguration(schema: schema, url: url))
      let context = ModelContext(previous)
      let show = PodvelinSchemaV5.Show(Fixtures.show)
      show.followedAt = .now
      show.etag = "\"v1\""
      context.insert(show)
      let episodes = (1...3).map { number in
        PodvelinSchemaV5.Episode(Fixtures.episode("e\(number)", published: .now), show: show)
      }
      for episode in episodes { context.insert(episode) }
      episodes[0].progress = 42
      let download = PodvelinSchemaV5.Download(episode: episodes[1], isAutomatic: true)
      context.insert(download)
      let playlist = PodvelinSchemaV5.Playlist(
        name: "Mix", orders: EpisodeOrders(display: .newest, playback: .newest))
      context.insert(playlist)
      let item = PodvelinSchemaV5.PlaylistItem(episode: episodes[2], rank: 0)
      context.insert(item)
      item.playlist = playlist
      try context.save()
    }

    let container = try PodvelinStore.makeContainer(at: url)
    let context = ModelContext(container)
    let show = try #require(context.first(FetchDescriptor<Show>()))
    #expect(show.isFollowed && show.etag == "\"v1\"")
    let stored = try context.fetch(Episode.stored(of: show.id)).sorted { $0.id < $1.id }
    #expect(stored.map(\.progress) == [42, 0, 0])
    #expect(stored.allSatisfy { $0.show === show })
    #expect(stored[1].download?.isAutomatic == true)
    let playlist = try #require(context.first(FetchDescriptor<Playlist>()))
    #expect(playlist.items.map(\.episode?.id) == ["e3"])
    let indexes = try indexedColumns(of: "ZEPISODE", in: url)
    #expect(indexes.contains { $0.first == "ZSHOW" && $0.count == 6 })
  }

  /// A store saved before shows remembered their filters opens with everything as it was, its
  /// shows listing all their episodes.
  @Test func storeFromThePreviousSchemaListsAllEpisodes() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Podvelin.store")
    do {
      let schema = Schema(versionedSchema: PodvelinSchemaV6.self)
      let previous = try ModelContainer(
        for: schema, configurations: ModelConfiguration(schema: schema, url: url))
      let context = ModelContext(previous)
      let show = PodvelinSchemaV6.Show(Fixtures.show)
      show.followedAt = .now
      show.displayOrder = .oldest
      context.insert(show)
      let episode = PodvelinSchemaV6.Episode(Fixtures.episode("e1", published: .now), show: show)
      episode.progress = 42
      context.insert(episode)
      try context.save()
    }

    let container = try PodvelinStore.makeContainer(at: url)
    let context = ModelContext(container)
    let show = try #require(context.first(FetchDescriptor<Show>()))
    #expect(show.isFollowed && show.displayOrder == .oldest && show.chosenEpisodeFilter == .all)
    #expect(show.listedEpisodes.map(\.progress) == [42])
  }

  /// A store saved while All Episodes was stored as no filter opens with its followed shows
  /// listing what they did. Other shows list all their episodes until followed, then their
  /// unplayed ones, as newly followed shows do.
  @Test func storeFromThePreviousSchemaKeepsWhatFollowedShowsList() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Podvelin.store")
    func show(_ id: String) -> PodcastShow {
      PodcastShow(
        id: id, title: id, author: "", summary: "",
        feedURL: URL(string: "https://example.com/\(id).xml")!, artworkURL: nil)
    }
    do {
      let schema = Schema(versionedSchema: PodvelinSchemaV7.self)
      let previous = try ModelContainer(
        for: schema, configurations: ModelConfiguration(schema: schema, url: url))
      let context = ModelContext(previous)
      for (id, followed, filter) in [
        ("all", true, nil), ("downloaded", true, .downloaded), ("browsed", false, nil),
      ] as [(String, Bool, EpisodeFilter?)] {
        let stored = PodvelinSchemaV7.Show(show(id))
        stored.followedAt = followed ? .now : nil
        stored.episodeFilter = filter
        context.insert(stored)
      }
      try context.save()
    }

    let container = try PodvelinStore.makeContainer(at: url)
    let library = Library(
      context: container.mainContext,
      preferences: AppPreferences(
        defaults: UserDefaults(suiteName: "PodvelinTests.\(UUID().uuidString)")!))
    func filter(_ id: String) throws -> EpisodeFilter {
      try library.episodeFilter(for: #require(container.mainContext.first(Show.withID(id))))
    }
    #expect(try filter("all") == .all)
    #expect(try filter("downloaded") == .downloaded)
    #expect(try filter("browsed") == .all)
    try library.toggleFollow(#require(container.mainContext.first(Show.withID("browsed"))))
    #expect(try filter("browsed") == .unplayed)
  }

  /// A show's page lists the episodes you last filtered it to, which, like its settings, keeps
  /// an unfollowed show stored.
  @Test func showsRememberTheirEpisodeFilters() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let show = Show(Fixtures.show)
    container.mainContext.insert(show)
    let library = Library(
      context: container.mainContext,
      preferences: AppPreferences(
        defaults: UserDefaults(suiteName: "PodvelinTests.\(UUID().uuidString)")!))
    #expect(library.episodeFilter(for: show) == .all)

    try library.setEpisodeFilter(.downloaded, for: show)
    let stored = try #require(ModelContext(container).first(Show.withID(show.id)))
    #expect(library.episodeFilter(for: stored) == .downloaded && show.hasOwnSettings)
  }

  /// A show you follow lists its unplayed episodes until you choose a filter. One you chose,
  /// All Episodes too, stays when you unfollow and follow again.
  @Test func followedShowsListUnplayedEpisodesUntilYouChoose() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let show = Show(Fixtures.show)
    container.mainContext.insert(show)
    let library = Library(
      context: container.mainContext,
      preferences: AppPreferences(
        defaults: UserDefaults(suiteName: "PodvelinTests.\(UUID().uuidString)")!))
    try library.toggleFollow(show)
    #expect(library.episodeFilter(for: show) == .unplayed)
    try library.toggleFollow(show)
    #expect(library.episodeFilter(for: show) == .all)

    try library.toggleFollow(show)
    try library.setEpisodeFilter(.all, for: show)
    try library.toggleFollow(show)
    try library.toggleFollow(show)
    #expect(library.episodeFilter(for: show) == .all && show.isFollowed)
  }

  /// A show's episodes are transcribed as they play only if the show, or else the app, says so.
  @Test func showsChooseAutomaticTranscripts() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let defaults = UserDefaults(suiteName: "PodvelinTests.\(UUID().uuidString)")!
    defaults.set(true, forKey: "automaticTranscripts")
    let show = Show(Fixtures.show)
    container.mainContext.insert(show)
    let off = Library(
      context: container.mainContext,
      preferences: AppPreferences(
        defaults: UserDefaults(suiteName: "PodvelinTests.\(UUID().uuidString)")!))
    let on = Library(
      context: container.mainContext, preferences: AppPreferences(defaults: defaults))
    #expect(on.transcribesAutomatically(show) && !off.transcribesAutomatically(show))

    try on.setTranscribesAutomatically(false, for: show)
    #expect(!on.transcribesAutomatically(show) && show.hasOwnSettings)
    try on.setTranscribesAutomatically(true, for: show)
    #expect(off.transcribesAutomatically(show))
  }

  /// A show takes on the language its feed gives, and keeps it when a feed gives none.
  @Test func showsKeepTheirLanguages() {
    var metadata = Fixtures.show
    let show = Show(metadata)
    metadata.language = "de-de"
    show.update(from: metadata)
    #expect(show.language == "de-de")
    metadata.language = nil
    show.update(from: metadata)
    #expect(show.metadata.language == "de-de")
  }

  /// The columns of each index on a table of a store, in order.
  private func indexedColumns(of table: String, in url: URL) throws -> [[String]] {
    var database: OpaquePointer?
    defer { sqlite3_close(database) }
    try #require(sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    let query = """
      SELECT list.name, info.name FROM pragma_index_list(?1) AS list,
        pragma_index_info(list.name) AS info ORDER BY list.name, info.seqno
      """
    try #require(sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK)
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(statement, 1, table, -1, transient)
    var columns: [String: [String]] = [:]
    while sqlite3_step(statement) == SQLITE_ROW {
      let index = String(cString: sqlite3_column_text(statement, 0))
      columns[index, default: []].append(String(cString: sqlite3_column_text(statement, 1)))
    }
    return Array(columns.values)
  }

  /// A store from the first schema opens with its places intact, and every context's own
  /// Play Next items, the active one's first, become the one Up Next. Feeds are read in full
  /// again so episodes get their seasons and numbers.
  @Test func storeFromTheFirstSchemaOpens() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Podvelin.store")
    func reference(_ id: String) -> PlaybackReference { PlaybackReference(id: id, episodeID: id) }
    let updated = Date(timeIntervalSinceReferenceDate: 0)
    func state(_ current: String, upcoming: [String], queued: [String])
      -> PodvelinSchemaV1.ContextPlayback
    {
      PodvelinSchemaV1.ContextPlayback(
        current: reference(current), anchor: reference(current), position: 12,
        updatedAt: updated, inserted: queued.map(reference), upcoming: upcoming.map(reference))
    }
    do {
      let schema = Schema(versionedSchema: PodvelinSchemaV1.self)
      let first = try ModelContainer(
        for: schema, configurations: ModelConfiguration(schema: schema, url: url))
      let context = ModelContext(first)
      let show = PodvelinSchemaV1.Show(Fixtures.show)
      show.etag = "\"v1\""
      context.insert(show)
      context.insert(
        PodvelinSchemaV1.PlaybackContextRecord(
          context: .show("s1"), state: state("e1", upcoming: ["e2"], queued: ["x"])))
      let active = PodvelinSchemaV1.PlaybackContextRecord(
        context: .playlist(UUID()), state: state("e3", upcoming: [], queued: ["y", "z"]))
      active.isActive = true
      context.insert(active)
      try context.save()
    }

    let container = try PodvelinStore.makeContainer(at: url)
    let context = ModelContext(container)
    let records = try context.fetch(FetchDescriptor<PlaybackContextRecord>())
    let show = try #require(records.first { $0.key == "show:s1" })
    #expect(
      show.state
        == ContextPlayback(
          current: reference("e1"), anchor: reference("e1"), position: 12, updatedAt: updated,
          upcoming: [reference("e2")]))
    #expect(show.checkpoint == nil)
    let upNext = try #require(try context.fetch(FetchDescriptor<UpNextRecord>()).first)
    #expect(upNext.items.map(\.id) == ["y", "z", "x"])
    #expect(try context.fetch(FetchDescriptor<Show>()).first?.etag == nil)
  }

  /// New Episodes lists each followed show's latest episode from the last 30 days, newest
  /// first, while it's unplayed and unstarted. Undated, upcoming, and dropped episodes don't
  /// count as a show's latest, and a played latest episode isn't replaced by an older one.
  @Test func newEpisodesListEachFollowedShowsLatestEpisode() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let now = Date.now
    func show(_ id: String, followed: Bool = true) -> Show {
      let show = Show(
        PodcastShow(
          id: id, title: id, author: "", summary: "",
          feedURL: URL(string: "https://example.com/\(id).xml")!, artworkURL: nil))
      show.followedAt = followed ? now : nil
      context.insert(show)
      return show
    }
    @discardableResult func add(_ id: String, daysAgo: Double?, to show: Show) -> Episode {
      let published = daysAgo.map { Fixtures.date(daysAgo: $0, from: now) }
      let episode = Episode(Fixtures.episode(id, published: published), show: show)
      context.insert(episode)
      return episode
    }
    let daily = show("daily")
    add("daily-latest", daysAgo: 0.5, to: daily)
    add("daily-earlier", daysAgo: 1.5, to: daily)
    add("daily-undated", daysAgo: nil, to: daily)
    add("daily-upcoming", daysAgo: -1, to: daily)
    add("daily-dropped", daysAgo: 0.2, to: daily).isListedInFeed = false
    let weekly = show("weekly")
    add("weekly-latest", daysAgo: 3, to: weekly)
    let caughtUp = show("caught-up")
    add("caught-up-played", daysAgo: 1, to: caughtUp).setPlayed(
      true, at: now, addingToHistory: false)
    add("caught-up-unplayed", daysAgo: 2, to: caughtUp)
    let started = show("started")
    add("started-latest", daysAgo: 1, to: started).recordProgress(60, duration: nil, at: now)
    add("started-earlier", daysAgo: 2, to: started)
    let quiet = show("quiet")
    add("quiet-latest", daysAgo: 31, to: quiet)
    add("unfollowed-latest", daysAgo: 1, to: show("unfollowed", followed: false))
    try context.save()

    let listed = EpisodeList(context: context) { try EpisodeList.newEpisodes(in: $0, now: now) }
    listed.findNow()
    #expect(listed.episodes().map(\.id) == ["daily-latest", "weekly-latest"])
    #expect(listed.episodes(limit: 1).map(\.id) == ["daily-latest"])
  }

  /// A show's listing finds its episodes, saved or not, and leaves out other shows' episodes,
  /// those dropped from its feed, and ones not yet given a show.
  @Test func showListingFindsOnlyTheShowsListedEpisodes() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    let other = Show(
      PodcastShow(
        id: "other", title: "Other", author: "", summary: "",
        feedURL: URL(string: "https://example.com/other.xml")!, artworkURL: nil))
    context.insert(show)
    context.insert(other)
    context.insert(Episode(Fixtures.episode("saved"), show: show))
    let dropped = Episode(Fixtures.episode("dropped"), show: show)
    dropped.isListedInFeed = false
    context.insert(dropped)
    context.insert(Episode(Fixtures.episode("elsewhere"), show: other))
    try context.save()
    context.insert(Episode(Fixtures.episode("unsaved"), show: show))
    context.insert(Episode(Fixtures.episode("showless"), show: nil))

    let listed = try context.fetch(Episode.listed(in: show.id))
    #expect(Set(listed.map(\.id)) == ["saved", "unsaved"])
  }

  @Test func continuePlayingListsEachContextAndStrayProgress() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episodes = (1...3).map { episode("e\($0)", in: show, context: context) }
    let queue = PlaybackQueue(context: context)
    queue.start(
      .show(show.id), entries: episodes.map { PlaybackEntry(episode: $0) }, startingAt: "e1",
      position: 0)
    queue.checkpoint(30, duration: nil)
    episodes[2].recordProgress(90, duration: nil, at: .distantPast)
    episodes[1].recordProgress(10, duration: nil, at: .now)
    episodes[1].setPlayed(true, at: .now, addingToHistory: true)

    let continuations = queue.continuations
    #expect(continuations.map(\.episode.id) == ["e1", "e3"])
    #expect(continuations.first?.context == .show(show.id))
    #expect(continuations.last?.context == nil)
    // Kept for later, as by an episode page, each plays its episode, in the show if it was
    // playing there.
    let occurrence = PlaybackOccurrence(context: .show(show.id), entryID: "e1")
    #expect(continuations.first?.lastingTarget == .occurrence(episodes[0], occurrence))
    #expect(continuations.last?.lastingTarget == .episode(episodes[2]))
  }

  /// An episode two contexts hold is listed once, where you last listened to it.
  @Test func continuePlayingListsAnEpisodeOnce() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let entry = PlaybackEntry(episode: episode("e1", in: show, context: context))
    let queue = PlaybackQueue(context: context)
    let playlist = PlaybackContextID.playlist(UUID())
    queue.start(entry.episode, now: .distantPast)
    queue.checkpoint(60, duration: nil, now: .distantPast)
    queue.start(playlist, entries: [entry], startingAt: "e1", position: 0)
    queue.checkpoint(120, duration: nil)

    #expect(queue.continuations.map(\.context) == [playlist])
  }

  /// An episode starts where you last listened to it, from whichever context, unless the
  /// context it plays in holds a place of its own there. A standalone episode has none.
  @Test func episodesStartAtTheirLatestProgressUnlessTheContextHoldsThem() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episodes = (1...3).map { episode("e\($0)", in: show, context: context) }
    let entries = episodes.map { PlaybackEntry(episode: $0) }
    let queue = PlaybackQueue(context: context)
    let playlist = PlaybackContextID.playlist(UUID())
    episodes[1].recordProgress(200, duration: nil, at: .now)

    queue.start(entries[0].episode)
    queue.checkpoint(60, duration: nil)
    queue.start(.show(show.id), entries: entries, startingAt: "e1")
    #expect(queue.resumePoint(for: .show(show.id))?.position == 60)
    queue.checkpoint(90, duration: nil)
    #expect(queue.resumePoint(for: .episode("e1"))?.position == 90)

    queue.start(playlist, entries: entries, startingAt: "e1", position: 10)
    let held = PlaybackOccurrence(context: playlist, entryID: "e1")
    #expect(queue.startPosition(for: episodes[0], as: held) == 10)
    #expect(queue.startPosition(for: episodes[0]) == 90)
    #expect(queue.advance())
    #expect(queue.current?.episode.id == "e2")
    #expect(queue.resumePoint(for: playlist)?.position == 200)

    #expect(queue.resume(.episode("e1")))
    #expect(queue.active?.state.position == 90)
  }

  /// An episode marked played is done in every context: one holding it continues after it.
  /// Finishing it in one context leaves the others' places.
  @Test func contextsContinueAfterAnEpisodeMarkedPlayed() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episodes = (1...3).map { episode("e\($0)", in: show, context: context) }
    let entries = episodes.map { PlaybackEntry(episode: $0) }
    let queue = PlaybackQueue(context: context)
    let place = PlaybackContextID.show(show.id)
    let playlist = PlaybackContextID.playlist(UUID())
    queue.start(place, entries: entries, startingAt: "e1")
    queue.checkpoint(1_200, duration: nil)
    queue.start(playlist, entries: entries, startingAt: "e1")
    queue.checkpoint(1_500, duration: nil)
    episodes[1].recordProgress(100, duration: nil, at: .now)
    queue.start(entries[2].episode)

    episodes[0].finish(at: .now)
    #expect(queue.resumePoint(for: place)?.entry.id == "e2")
    #expect(queue.resumePoint(for: playlist)?.entry.id == "e1")
    #expect(queue.resumePoint(for: playlist)?.position == 1_500)

    episodes[0].setPlayed(false, at: .now, addingToHistory: false)
    episodes[0].setPlayed(true, at: .now, addingToHistory: false)
    let held = PlaybackOccurrence(context: place, entryID: "e1")
    #expect(queue.startPosition(for: episodes[0], as: held) == 0)
    #expect(queue.resumePoint(for: place)?.entry.id == "e2")
    #expect(queue.resumePoint(for: place)?.position == 100)
    #expect(!queue.hasUnfinishedContext(for: episodes[0]))
    #expect(!queue.continuations.contains { $0.episode.id == "e1" })

    #expect(queue.resume(playlist))
    #expect(queue.current?.episode.id == "e2")
    #expect(queue.active?.state.position == 100)
  }

  /// Marking played an episode that finished in one context makes it done in the others.
  @Test func markingAFinishedEpisodePlayedMarksIt() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let finished = episode("e1", in: show, context: context)
    finished.finish(at: .distantPast)
    let library = Library(
      context: context,
      preferences: AppPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!))

    try library.setPlayed(true, for: [finished])
    #expect(finished.isMarkedPlayed && finished.playedAt == .distantPast)
  }

  /// Moving on passes over the episodes after it that are marked played, as when you mark a
  /// whole show played while listening. An episode you queue plays even if it's played.
  @Test func movingOnPassesOverEpisodesMarkedPlayed() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    show.followedAt = .now
    context.insert(show)
    let episodes = (1...4).map { episode("e\($0)", in: show, context: context) }
    let entries = episodes.map { PlaybackEntry(episode: $0) }
    let queue = PlaybackQueue(context: context)
    let place = PlaybackContextID.show(show.id)
    queue.start(place, entries: entries, startingAt: "e1")
    for episode in episodes.prefix(3) { episode.setPlayed(true, at: .now, addingToHistory: false) }
    #expect(queue.enqueue(episodes[1], first: true))

    #expect(queue.advance())
    #expect(queue.current?.episode.id == "e2")
    #expect(queue.advance())
    #expect(queue.current?.episode.id == "e4")

    queue.start(entries[3].episode)
    #expect(queue.record(for: place)?.state.current?.episodeID == "e4")
    episodes[3].setPlayed(true, at: .now, addingToHistory: false)
    #expect(queue.resumePoint(for: place) == nil)
  }

  /// Listening again to an episode that finished or was marked played makes it unplayed
  /// with a place to continue.
  @Test func listeningAgainMakesAPlayedEpisodeUnplayed() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let finished = episode("e1", in: show, context: context)
    let marked = episode("e2", in: show, context: context)
    finished.finish(at: .distantPast)
    marked.setPlayed(true, at: .distantPast, addingToHistory: false)

    for episode in [finished, marked] {
      episode.recordProgress(0, duration: nil, at: .now)
      #expect(episode.isPlayed)
      episode.recordProgress(600, duration: nil, at: .now)
      #expect(!episode.isPlayed && !episode.isMarkedPlayed)
    }
    let queue = PlaybackQueue(context: context)
    #expect(Set(queue.continuations.map(\.episode.id)) == ["e1", "e2"])
  }

  /// A feed compared with the stored episodes off the main thread, as a refresh does.
  private func update(
    _ feed: PodcastFeed, reading container: ModelContainer,
    requestedURL: URL = Fixtures.feedURL, etag: String? = nil
  ) async -> FeedUpdate {
    let archive = await BackgroundCatalog(modelContainer: container).archive(of: feed.show.id)
    return FeedUpdate(
      feed, comparedWith: archive,
      validation: FeedValidation(
        fetchedAt: .now, etag: etag, lastModified: nil, requestedURL: requestedURL))
  }

  @Test func feedRefreshKeepsIdentityProgressAndReferencedEpisodes() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let catalog = CatalogStore(context: context)
    let first = PodcastFeed(
      show: Fixtures.show,
      episodes: [
        Fixtures.episode("kept", published: .now, audio: "https://cdn.example.com/a.mp3?t=1"),
        Fixtures.episode("saved", published: .now),
        Fixtures.episode("dropped", published: .now),
      ])
    #expect(try await catalog.apply(await update(first, reading: container, etag: "1")) == nil)

    let stored = try context.fetch(FetchDescriptor<Episode>())
    try #require(stored.count == 3)
    stored.first { $0.id == "kept" }?.recordProgress(120, duration: nil, at: .now)
    stored.first { $0.id == "saved" }?.savedAt = .now
    try context.save()

    let refreshed = PodcastFeed(
      show: Fixtures.show,
      episodes: [
        Fixtures.episode("kept", published: .now, audio: "https://cdn.example.com/a.mp3?t=2")
      ])
    #expect(try await catalog.apply(await update(refreshed, reading: container, etag: "2")) == nil)

    let after = try ModelContext(container).fetch(FetchDescriptor<Episode>())
    let byID = Dictionary(uniqueKeysWithValues: after.map { ($0.id, $0) })
    #expect(byID["kept"]?.audioURL.query == "t=2")
    #expect(byID["kept"]?.progress == 120)
    #expect(byID["saved"]?.isListedInFeed == false)
    #expect(byID["dropped"] == nil)
    let reader = BackgroundCatalog(modelContainer: container)
    #expect(await reader.validators(for: Fixtures.show.id)?.etag == "2")
  }

  /// A refresh reports a show only when its feed changes the show's episodes or their order,
  /// so what plays after them isn't rebuilt from all of its episodes for an unchanged feed.
  @Test func refreshReportsShowsWhoseEpisodesChange() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let catalog = CatalogStore(context: container.mainContext)
    var reported: [String] = []
    catalog.onEpisodesChange = { reported.append($0) }
    let first = PodcastFeed(show: Fixtures.show, episodes: [Fixtures.episode("a", published: .now)])
    #expect(try await catalog.apply(await update(first, reading: container)) == nil)
    #expect(reported == [Fixtures.show.id])

    #expect(try await catalog.apply(await update(first, reading: container)) == nil)
    #expect(reported.count == 1)

    var serial = Fixtures.show
    serial.isSerial = true
    let reordered = PodcastFeed(show: serial, episodes: first.episodes)
    #expect(try await catalog.apply(await update(reordered, reading: container)) == nil)
    let added = PodcastFeed(
      show: serial, episodes: first.episodes + [Fixtures.episode("b", published: .now)])
    #expect(try await catalog.apply(await update(added, reading: container)) == nil)
    #expect(reported.count == 3)
  }

  /// An episode kept after its feed drops it isn't a change each time the feed is read.
  @Test func episodesKeptWithoutTheirFeedArentChanges() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let catalog = CatalogStore(context: context)
    let published = Date.now
    let kept = Fixtures.episode("kept", published: published)
    let listed = Fixtures.episode("listed", published: published)
    let first = PodcastFeed(show: Fixtures.show, episodes: [kept, listed])
    #expect(try await catalog.apply(await update(first, reading: container)) == nil)
    let saved = try #require(context.first(Episode.withID("kept")))
    saved.savedAt = .now
    try context.save()

    let later = PodcastFeed(show: Fixtures.show, episodes: [listed])
    let dropped = await update(later, reading: container)
    #expect(dropped.missing == ["kept"])
    #expect(!(await catalog.background.holds(dropped)))
    #expect(try await catalog.apply(dropped) == nil)
    let again = await update(later, reading: container)
    #expect(!again.changesEpisodes)
    #expect(await catalog.background.holds(again))

    // It goes once you're done with it.
    saved.savedAt = nil
    try context.save()
    #expect(await update(later, reading: container).missing == ["kept"])
  }

  /// What you do to a show while its new episodes are added stays, and the main context sees
  /// the episodes.
  @Test func addingEpisodesLeavesTheirShowAlone() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let catalog = CatalogStore(context: context)
    let id = try catalog.open(Fixtures.show)
    let show = try #require(context.first(Show.withID(id)))
    let feed = PodcastFeed(
      show: Fixtures.show,
      episodes: (1...1_000).map { Fixtures.episode("e\($0)", published: .now) })
    let update = await update(feed, reading: container)
    async let applied = catalog.apply(update)
    for _ in 0..<40 {
      show.followedAt = .now
      show.playbackRate = 1.5
      try context.save()
      await Task.yield()
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(try await applied == nil)

    let stored = try #require(ModelContext(container).first(Show.withID(id)))
    #expect(stored.isFollowed && stored.playbackRate == 1.5 && stored.fetchedAt != nil)
    #expect(show.listedEpisodeCount == 1_000)
    #expect(try context.fetchCount(Episode.stored(of: id)) == 1_000)
  }

  /// New Episodes follow what's saved, wherever it's saved from.
  @Test func newEpisodesFollowTheStore() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let catalog = CatalogStore(context: context)
    let id = try catalog.open(Fixtures.show)
    let listed = EpisodeList(context: context) { try EpisodeList.newEpisodes(in: $0) }
    listed.findNow()
    func settles(_ ids: [String]) async -> Bool {
      for _ in 0..<200 where listed.episodes().map(\.id) != ids {
        try? await Task.sleep(for: .milliseconds(10))
      }
      return listed.episodes().map(\.id) == ids
    }
    #expect(listed.identifiers == [])
    let feed = PodcastFeed(
      show: Fixtures.show, episodes: [Fixtures.episode("e1", published: .now)])
    #expect(try await catalog.apply(await update(feed, reading: container)) == nil)
    try #require(context.first(Show.withID(id))).followedAt = .now
    try context.save()
    #expect(await settles(["e1"]))

    let next = Fixtures.episode("e2", published: .now)
    try await catalog.background.add([next], to: id)
    #expect(await settles(["e2"]))

    let removed = try #require(context.first(Episode.withID("e2")))
    context.delete(removed)
    try context.save()
    #expect(listed.identifiers == [])
    #expect(listed.episode(removed.persistentModelID) == nil)
    #expect(await settles(["e1"]))
    try #require(context.first(Episode.withID("e1"))).setPlayed(
      true, at: .now, addingToHistory: false)
    try context.save()
    #expect(await settles([]))
  }

  /// An episode without artwork of its own shows its show's, even once that changes, as does
  /// one stored with the show's artwork as its own, as episodes were before they kept only
  /// their own.
  @Test func episodesFollowTheirShowsArtwork() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let catalog = CatalogStore(context: context)
    var show = Fixtures.show
    show.artworkURL = URL(string: "https://example.com/old.jpg")
    let first = PodcastFeed(
      show: show,
      episodes: [
        Fixtures.episode("plain"),
        Fixtures.episode("own", artwork: "https://example.com/own.jpg"),
        Fixtures.episode("copied", artwork: "https://example.com/old.jpg"),
      ])
    #expect(try await catalog.apply(await update(first, reading: container)) == nil)
    // Kept once the feed drops it, so only the show's change can update it.
    try context.fetch(FetchDescriptor<Episode>()).first { $0.id == "copied" }?.savedAt = .now
    try context.save()

    show.artworkURL = URL(string: "https://example.com/new.jpg")
    let refreshed = PodcastFeed(
      show: show,
      episodes: [
        Fixtures.episode("plain"), Fixtures.episode("own", artwork: "https://example.com/own.jpg"),
      ])
    #expect(try await catalog.apply(await update(refreshed, reading: container)) == nil)

    let after = try ModelContext(container).fetch(FetchDescriptor<Episode>())
    let artwork = Dictionary(
      uniqueKeysWithValues: after.map { ($0.id, $0.effectiveArtworkURL?.lastPathComponent) })
    #expect(artwork == ["plain": "new.jpg", "own": "own.jpg", "copied": "new.jpg"])
  }

  /// A Save, listening progress, or Play Next can land between comparing a feed and
  /// applying it. Each survives, and an episode the feed dropped meanwhile stays while
  /// anything refers to it.
  @Test func refreshKeepsChangesMadeWhileTheFeedWasCompared() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    var queued = Set<String>()
    let catalog = CatalogStore(context: context) { queued }
    let first = PodcastFeed(
      show: Fixtures.show,
      episodes: [
        Fixtures.episode("updated", published: .now, audio: "https://cdn.example.com/a.mp3?t=1"),
        Fixtures.episode("saved", published: .now),
        Fixtures.episode("queued", published: .now),
      ])
    #expect(try await catalog.apply(await update(first, reading: container)) == nil)

    // The publisher changes one enclosure and drops the other two episodes.
    let refresh = await update(
      PodcastFeed(
        show: Fixtures.show,
        episodes: [
          Fixtures.episode("updated", published: .now, audio: "https://cdn.example.com/a.mp3?t=2")
        ]), reading: container)
    let stored = try context.fetch(FetchDescriptor<Episode>())
    let byID = Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0) })
    byID["updated"]?.savedAt = .now
    byID["updated"]?.recordProgress(123, duration: nil, at: .now)
    byID["saved"]?.savedAt = .now
    try context.save()
    queued.insert("queued")
    #expect(try await catalog.apply(refresh) == nil)

    let after = try ModelContext(container).fetch(FetchDescriptor<Episode>())
    let reread = Dictionary(uniqueKeysWithValues: after.map { ($0.id, $0) })
    #expect(reread["updated"]?.audioURL.query == "t=2")
    #expect(reread["updated"]?.isSaved == true)
    #expect(reread["updated"]?.progress == 123)
    #expect(reread["saved"]?.isSaved == true)
    #expect(reread["saved"]?.isListedInFeed == false)
    #expect(reread["queued"]?.isListedInFeed == false)
  }

  @Test func listingFiltersDatedAndUndatedEpisodes() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    func add(_ id: String, daysAgo: Double?) -> Episode {
      let published = daysAgo.map { Fixtures.date(daysAgo: $0) }
      let episode = Episode(Fixtures.episode(id, published: published), show: show)
      context.insert(episode)
      return episode
    }
    add("played", daysAgo: 1).setPlayed(true, at: .now, addingToHistory: false)
    add("saved", daysAgo: 2).savedAt = .now
    let failed = Download(episode: add("failed", daysAgo: 3), isAutomatic: false)
    failed.status = .failed
    let downloaded = Download(episode: add("downloaded", daysAgo: nil), isAutomatic: false)
    downloaded.status = .available
    add("unlisted", daysAgo: 4).isListedInFeed = false
    for download in [failed, downloaded] { context.insert(download) }
    try context.save()

    #expect(show.episodes(in: .newest).map(\.id) == ["played", "saved", "failed", "downloaded"])
    #expect(
      show.episodes(in: .oldest, filter: .unplayed).map(\.id) == ["failed", "saved", "downloaded"])
    #expect(show.episodes(in: .newest, filter: .saved).map(\.id) == ["saved"])
    #expect(show.episodes(in: .newest, filter: .downloaded).map(\.id) == ["downloaded"])
    #expect(show.listedEpisodeCount == 4)
  }

  /// Library → Shows → All lists the shows you follow, then each one you don't with an
  /// episode saved or downloaded, once, most recently saved or downloaded first.
  @Test func allShowsAddShowsWithSavedOrDownloadedEpisodes() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    func show(_ id: String, followed: Date? = nil) -> Show {
      let show = Show(
        PodcastShow(
          id: id, title: id, author: "", summary: "",
          feedURL: URL(string: "https://example.com/\(id).xml")!, artworkURL: nil))
      show.followedAt = followed
      context.insert(show)
      return show
    }
    func episode(_ id: String, of show: Show) -> Episode {
      let episode = Episode(Fixtures.episode(id), show: show)
      context.insert(episode)
      return episode
    }
    func download(_ episode: Episode, _ status: Download.Status, daysAgo: Double) {
      let download = Download(episode: episode, isAutomatic: false)
      download.status = status
      download.requestedAt = Fixtures.date(daysAgo: daysAgo)
      context.insert(download)
    }
    _ = show("followed", followed: .now)
    let savedToo = show("followed-saved", followed: Fixtures.date(daysAgo: 1))
    episode("f1", of: savedToo).savedAt = .now
    let saved = show("saved")
    let s1 = episode("s1", of: saved)
    let s2 = episode("s2", of: saved)
    s1.savedAt = Fixtures.date(daysAgo: 3)
    s2.savedAt = Fixtures.date(daysAgo: 5)
    download(episode("d1", of: show("downloaded")), .available, daysAgo: 2)
    let both = show("both")
    let b1 = episode("b1", of: both)
    let b2 = episode("b2", of: both)
    b1.savedAt = Fixtures.date(daysAgo: 6)
    download(b2, .available, daysAgo: 4)
    download(episode("t1", of: show("transferring")), .transferring, daysAgo: 0)
    download(episode("x1", of: show("failed")), .failed, daysAgo: 0)
    _ = episode("n1", of: show("nothing"))
    try context.save()

    func all() throws -> [String] {
      LibraryQuery.allShows(
        followed: try context.fetch(LibraryQuery.followedShows),
        saved: try context.fetch(LibraryQuery.savedEpisodes),
        downloads: try context.fetch(LibraryQuery.downloads)
      ).map(\.id)
    }
    #expect(try all() == ["followed", "followed-saved", "downloaded", "saved", "both"])

    // Unfollowing keeps a show with an episode saved; unsaving and removing downloads drop it.
    savedToo.followedAt = nil
    for episode in [s1, s2] { episode.savedAt = nil }
    try context.save()
    #expect(try all() == ["followed", "followed-saved", "downloaded", "both"])
    b1.savedAt = nil
    if let download = b2.download { context.delete(download) }
    try context.save()
    #expect(try all() == ["followed", "followed-saved", "downloaded"])
  }

  /// Mark Filtered as Played and Unplayed reach every episode the filter lists, more than a
  /// show's page shows, and no other.
  @Test func markingFilteredEpisodesReachesEveryMatchAndNoOther() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let library = Library(
      context: context,
      preferences: AppPreferences(
        defaults: UserDefaults(suiteName: "PodvelinTests.\(UUID().uuidString)")!))
    let episodes = (0..<24).map { index in
      let episode = Episode(
        Fixtures.episode("e\(index)", published: Fixtures.date(daysAgo: Double(index))), show: show)
      context.insert(episode)
      if index.isMultiple(of: 2) { episode.savedAt = .now }
      return episode
    }
    try context.save()
    let saved = episodes.filter(\.isSaved).map(\.id)

    try library.setPlayed(true, for: show.episodes(in: .newest, filter: .saved))
    #expect(episodes.filter(\.isPlayed).map(\.id) == saved)

    try library.setPlayed(true, for: show.episodes(in: .newest, filter: .unplayed))
    #expect(episodes.filter { !$0.isPlayed }.isEmpty)

    try library.setPlayed(false, for: show.episodes(in: .newest, filter: .saved))
    #expect(episodes.filter { !$0.isPlayed }.map(\.id) == saved)
  }

  /// Search finds stored episodes by title, the most recent first, whether few or many match.
  @Test func searchFindsTheLatestEpisodes() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    for number in 1...600 {
      let published = number == 5 ? nil : Fixtures.date(daysAgo: Double(number * 7 % 601))
      let episode = Episode(Fixtures.episode("e\(number)", published: published), show: show)
      episode.title = number <= 5 ? "Rare \(number)" : "Common \(number)"
      context.insert(episode)
    }
    try context.save()
    let catalog = BackgroundCatalog(modelContainer: container)
    #expect(try await catalog.episodes(titled: "RARE") == ["e1", "e2", "e3", "e4", "e5"])
    #expect(try await catalog.episodes(titled: "rare", limit: 2) == ["e1", "e2"])
    #expect(try await catalog.episodes(titled: "nothing").isEmpty)
    let common = try context.fetch(FetchDescriptor<Episode>()).filter {
      $0.title.hasPrefix("Common")
    }.sorted { $0.publishedAt! > $1.publishedAt! }.prefix(24).map(\.id)
    #expect(try await catalog.episodes(titled: "common") == common)
    #expect(await catalog.shows(matching: Fixtures.show.title).map(\.id) == [show.id])
  }

  /// See All's list, found off the main thread, is the show's in either order, whole, filtered,
  /// or searched, whether it goes by date or in sequence.
  @Test(arguments: [false, true]) func listsFoundInTheBackgroundMatch(serial: Bool) async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    show.isSerial = serial
    context.insert(show)
    for number in 1...30 {
      var metadata = Fixtures.episode(
        "e\(number)", published: number % 7 == 0 ? nil : Fixtures.date(daysAgo: Double(number)))
      metadata.season = number % 3
      metadata.episodeNumber = number % 5
      let episode = Episode(metadata, show: show)
      context.insert(episode)
      if number % 2 == 0 { episode.playedAt = .now }
      if number == 30 { episode.isListedInFeed = false }
    }
    try context.save()
    let id = show.id
    let list = EpisodeList(context: context)
    #expect(list.identifiers == nil)
    for order in [EpisodeOrder.newest, .oldest] {
      for filter in [EpisodeFilter.all, .unplayed] {
        for term in ["", "EPISODE E1"] {
          await list.find {
            try EpisodeListing(
              showID: id, order: order, filter: filter, inSequence: serial, matching: term
            ).identifiers(in: $0)
          }
          let expected = show.episodes(in: order, filter: filter).filter {
            term.isEmpty || $0.title.localizedStandardContains(term)
          }
          try #require(!expected.isEmpty)
          #expect(list.episodes().map(\.id) == expected.map(\.id))
          #expect(list.identifiers?.compactMap { list.episode($0)?.id } == expected.map(\.id))
        }
      }
    }
  }

  @Test func releasesSkipUndatedAndFutureEpisodes() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    for (id, days) in [("older", 5.0), ("newer", 2.0), ("newest", 1.0), ("future", -1.0)] {
      let published = Fixtures.date(daysAgo: days)
      context.insert(Episode(Fixtures.episode(id, published: published), show: show))
    }
    context.insert(Episode(Fixtures.episode("undated"), show: show))
    try context.save()

    let releases = Episode.releases(of: show.id, after: Fixtures.date(daysAgo: 3), through: .now)
    #expect(try context.fetch(releases).map(\.id) == ["newest", "newer"])
  }

  @Test func showListsStoredEpisodesInEitherOrder() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let catalog = CatalogStore(context: container.mainContext)
    let id = try catalog.open(Fixtures.show)
    let show = try #require(
      try container.mainContext.fetch(FetchDescriptor<Show>(predicate: #Predicate { $0.id == id }))
        .first)
    #expect(show.listedEpisodes.isEmpty)

    let feed = PodcastFeed(
      show: Fixtures.show,
      episodes: [
        Fixtures.episode("undated"),
        Fixtures.episode("old", published: Fixtures.date(daysAgo: 2)),
        Fixtures.episode("new", published: Fixtures.date(daysAgo: 1)),
      ])
    #expect(try await catalog.apply(await update(feed, reading: container)) == nil)

    #expect(show.episodes(in: .newest).map(\.id) == ["new", "old", "undated"])
    #expect(show.episodes(in: .oldest).map(\.id) == ["old", "new", "undated"])
    #expect(show.episodes(in: .oldest, limit: 1).map(\.id) == ["old"])
    #expect(show.hasListedEpisodes)
  }

  /// Lists mark trailers and bonus episodes in any show, and number a serial show's.
  @Test func labelsTypesAndSerialNumbers() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    func episode(season: Int?, number: Int?, kind: EpisodeKind?) -> Episode {
      var metadata = Fixtures.episode(UUID().uuidString)
      metadata.season = season
      metadata.episodeNumber = number
      metadata.kind = kind
      let episode = Episode(metadata, show: show)
      context.insert(episode)
      return episode
    }
    let numbered = episode(season: 2, number: 5, kind: .full)
    let unseasoned = episode(season: nil, number: 3, kind: nil)
    let trailer = episode(season: 1, number: nil, kind: .trailer)
    let bonus = episode(season: nil, number: nil, kind: .bonus)

    #expect(numbered.numberLabel == nil)
    #expect(trailer.numberLabel == "Trailer")
    show.isSerial = true
    #expect(numbered.numberLabel == "S2 E5")
    #expect(unseasoned.numberLabel == "Episode 3")
    #expect(bonus.numberLabel == "Bonus")
    #expect(show.latestSeason == 2)
    numbered.isListedInFeed = false
    #expect(show.latestSeason == 1)
  }

  /// Episodes released at the same time, as a serial show's often are, go by their number.
  @Test func episodesReleasedTogetherGoByTheirNumber() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let catalog = CatalogStore(context: container.mainContext)
    let id = try catalog.open(Fixtures.show)
    let show = try #require(container.mainContext.first(Show.withID(id)))
    let released = Fixtures.date(daysAgo: 1)
    let episodes = [("c", 1), ("a", 3), ("b", 2)].map { id, number in
      var episode = Fixtures.episode(id, published: released)
      episode.episodeNumber = number
      return episode
    }
    let feed = PodcastFeed(show: Fixtures.show, episodes: episodes)
    #expect(try await catalog.apply(await update(feed, reading: container)) == nil)

    #expect(show.episodes(in: .oldest).map(\.episodeNumber) == [1, 2, 3])
    #expect(show.episodes(in: .newest).map(\.episodeNumber) == [3, 2, 1])
  }

  /// A serial show goes in its sequence by season and number, whenever each episode came out.
  @Test func serialShowsGoInSequence() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    show.isSerial = true
    context.insert(show)
    let episodes: [(String, Int?, Int?, EpisodeKind?, Double)] = [
      ("unseasoned", nil, 5, .full, 200), ("s1-trailer", 1, nil, .trailer, 100),
      ("s1e2", 1, 2, .full, 99), ("s1e1-bonus", 1, 1, .bonus, 98), ("s1-bonus", 1, nil, .bonus, 97),
      ("s1e1", 1, 1, .full, 90), ("s2e2", 2, 2, nil, 30), ("s2e1", 2, 1, nil, 40),
      ("s2-trailer", 2, nil, .trailer, 50),
    ]
    for (id, season, number, kind, daysAgo) in episodes {
      var metadata = Fixtures.episode(id, published: Fixtures.date(daysAgo: daysAgo))
      metadata.season = season
      metadata.episodeNumber = number
      metadata.kind = kind
      context.insert(Episode(metadata, show: show))
    }
    let sequence = [
      "s1-trailer", "s1e1", "s1e1-bonus", "s1e2", "s1-bonus", "s2-trailer", "s2e1", "s2e2",
      "unseasoned",
    ]

    #expect(show.episodes(in: .oldest).map(\.id) == sequence)
    #expect(show.episodes(in: .newest).map(\.id) == sequence.reversed())
    #expect(show.episodes(in: .oldest, limit: 2).map(\.id) == ["s1-trailer", "s1e1"])
    show.isSerial = false
    #expect(show.episodes(in: .oldest).first?.id == "unseasoned")
  }

  /// Play starts a show with its trailer for someone new to the show, the latest season's in a
  /// serial show, and otherwise at a serial show's latest season.
  @Test func playStartsWithTrailerThenLatestSeason() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    show.isSerial = true
    context.insert(show)
    let episodes: [(String, Int?, Int?, EpisodeKind?, Double)] = [
      ("s1-trailer", 1, nil, .trailer, 100), ("s1e1", 1, 1, .full, 90),
      ("s2-trailer", 2, nil, .trailer, 50), ("s2-bonus", 2, 1, .bonus, 45), ("s2e1", 2, 1, nil, 40),
      ("s2e2", 2, 2, nil, 30), ("s3-trailer", 3, nil, .trailer, 1),
    ]
    var stored: [String: Episode] = [:]
    for (id, season, number, kind, daysAgo) in episodes {
      var metadata = Fixtures.episode(id, published: Fixtures.date(daysAgo: daysAgo))
      metadata.season = season
      metadata.episodeNumber = number
      metadata.kind = kind
      stored[id] = Episode(metadata, show: show)
      context.insert(stored[id]!)
    }

    #expect(Show.seasonStart(in: show.episodes(in: .oldest))?.id == "s2e1")
    #expect(show.presentedTrailer?.id == "s3-trailer")
    show.isSerial = false
    #expect(show.trailer?.id == "s1-trailer")
    show.isSerial = true
    stored["s3-trailer"]?.playedAt = .now
    #expect(show.presentedTrailer == nil)
    stored["s3-trailer"]?.playedAt = nil
    show.followedAt = .now
    #expect(show.presentedTrailer == nil)

    // Play passes over episodes you've played, unless you've played them all.
    #expect(show.startingEpisode(in: .oldest)?.id == "s2e1")
    stored["s2e1"]?.finish(at: .now)
    #expect(show.startingEpisode(in: .oldest)?.id == "s2-bonus")
    for episode in stored.values { episode.finish(at: .now) }
    #expect(show.startingEpisode(in: .oldest)?.id == "s2e1")
    show.isSerial = false
    #expect(show.startingEpisode(in: .newest)?.id == "s3-trailer")
    stored["s2e1"]?.playedAt = nil
    #expect(show.startingEpisode(in: .newest)?.id == "s2e1")
  }

  /// A directory result can still list the address a publisher moved away from. Whichever
  /// address opens first, both end up as one show.
  @Test(arguments: [false, true])
  func movedFeedStaysOneShow(newAddressFirst: Bool) async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let catalog = CatalogStore(context: container.mainContext)
    let reader = BackgroundCatalog(modelContainer: container)
    // Opens a listing and stores its feed, which always ends at the new address.
    func load(_ source: PodcastShow) async throws -> String {
      _ = try catalog.open(source)
      let id = await reader.identifier(
        for: await reader.resolved(source), resolvedURL: Self.newURL)
      #expect(
        try await catalog.apply(
          await update(Self.movedFeed(as: id), reading: container, requestedURL: source.feedURL))
          == nil)
      return id
    }

    let order = newAddressFirst ? [Self.newURL, Self.oldURL] : [Self.oldURL, Self.newURL]
    let first = try await load(Self.listing(order[0]))
    let second = try await load(Self.listing(order[1]))

    #expect(first == second)
    let shows = try ModelContext(container).fetch(FetchDescriptor<Show>())
    #expect(shows.filter { !$0.isPlaceholder }.map(\.id) == [first])
    #expect(await reader.resolved(Self.listing(Self.oldURL)).id == first)
  }

  /// Both addresses of a moved feed can load at once, each compared before either is stored.
  /// The one stored second joins the first one's show.
  @Test func feedLoadedAtTwoAddressesAtOnceStaysOneShow() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let catalog = CatalogStore(context: container.mainContext)
    let reader = BackgroundCatalog(modelContainer: container)
    var ids: [String] = []
    var updates: [FeedUpdate] = []
    for url in [Self.oldURL, Self.newURL] {
      let id = await reader.identifier(for: Self.listing(url), resolvedURL: Self.newURL)
      ids.append(id)
      updates.append(
        await update(Self.movedFeed(as: id), reading: container, requestedURL: url))
    }
    try #require(ids[0] != ids[1])

    #expect(try await catalog.apply(updates[0]) == nil)
    let owner = try await catalog.apply(updates[1])
    #expect(owner == ids[0])
    let joined = await update(
      Self.movedFeed(as: ids[0]), reading: container, requestedURL: Self.newURL)
    #expect(try await catalog.apply(joined) == nil)

    let fresh = ModelContext(container)
    #expect(try fresh.fetch(FetchDescriptor<Show>()).map(\.id) == [ids[0]])
    #expect(try fresh.fetchCount(FetchDescriptor<Episode>()) == 1)
  }

  /// A request redirected permanently can find the feed unchanged. The show moves to the
  /// new address anyway, so it keeps refreshing once the old one is retired.
  @Test func unchangedFeedAtANewAddressMovesTheShow() async throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let catalog = CatalogStore(context: container.mainContext)
    let id = Self.listing(Self.oldURL).id
    let feed = PodcastFeed(
      show: PodcastShow(
        id: id, title: "Moved", author: "", summary: "", feedURL: Self.oldURL, artworkURL: nil),
      episodes: [Fixtures.episode("e1", published: .now)])
    #expect(
      try await catalog.apply(await update(feed, reading: container, requestedURL: Self.oldURL))
        == nil)

    try catalog.recordValidation(
      for: id, at: .now, etag: "2", lastModified: nil, address: Self.newURL)

    let reader = BackgroundCatalog(modelContainer: container)
    #expect(await reader.resolved(Self.listing(Self.oldURL)).feedURL == Self.newURL)
    #expect(await reader.identifier(for: Self.listing(Self.newURL)) == id)
  }

  private static let oldURL = URL(string: "https://old.example.com/feed.xml")!
  private static let newURL = URL(string: "https://new.example.com/feed.xml")!

  /// A directory listing for a feed address.
  private static func listing(_ url: URL) -> PodcastShow {
    PodcastShow(
      id: PodcastURL.digest(url.absoluteString), title: "Moved", author: "", summary: "",
      feedURL: url, artworkURL: nil)
  }

  /// The moved feed, which always ends at the new address, parsed as a show.
  private static func movedFeed(as id: String) -> PodcastFeed {
    PodcastFeed(
      show: PodcastShow(
        id: id, title: "Moved", author: "", summary: "", feedURL: newURL, artworkURL: nil),
      episodes: [Fixtures.episode("e1", published: .now)])
  }

  /// The same episode with a place in a show and in a playlist: only the active context's
  /// place is loaded, while rows for the episode itself follow the player.
  @Test func contextPlacesMatchTheirOwnContext() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let episodes = (1...2).map { episode("e\($0)", in: show, context: context) }
    let entries = episodes.map { PlaybackEntry(episode: $0) }
    let queue = PlaybackQueue(context: context)
    let playlist = PlaybackContextID.playlist(UUID())
    queue.start(.show(show.id), entries: entries, startingAt: "e1", position: 120)
    queue.start(playlist, entries: entries, startingAt: "e1", position: 600)
    let playback = PlaybackController(
      queue: queue, preferences: AppPreferences(defaults: isolated()))

    #expect(!playback.isLoaded(.place(.show(show.id))))
    #expect(playback.isLoaded(.place(playlist)))
    #expect(playback.position(of: .place(.show(show.id))) == 120)
    #expect(playback.position(of: .place(playlist)) == 600)
    let continuations = queue.continuations
    #expect(
      continuations.filter { playback.isLoaded(.continuation($0)) }.map(\.context) == [playlist])
    #expect(playback.isLoaded(.episode(episodes[0])))
    let inShow = PlaybackOccurrence(context: .show(show.id), entryID: "e1")
    #expect(playback.isLoaded(.occurrence(episodes[0], inShow)))
    let again = PlaybackOccurrence(context: playlist, entryID: "e1-again")
    #expect(!playback.isLoaded(.occurrence(episodes[0], again)))
  }

  @Test func playlistsKeepManualOrderAndDuplicates() throws {
    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let show = Show(Fixtures.show)
    context.insert(show)
    let a = episode("a", in: show, context: context)
    let b = episode("b", in: show, context: context)
    let library = Library(context: context, preferences: AppPreferences(defaults: isolated()))
    let playlist = try library.createPlaylist(named: " Mix ", containing: a)
    try library.add(b, to: playlist)
    try library.add(a, to: playlist)
    try library.moveItems(in: playlist, fromOffsets: [2], toOffset: 0)

    #expect(playlist.name == "Mix")
    #expect(
      library.items(in: playlist, order: .manual).compactMap(\.episode?.id) == ["a", "a", "b"])
    #expect(throws: LibraryError.self) { try library.createPlaylist(named: "  ") }
  }

  private func isolated() -> UserDefaults {
    let name = "PodvelinTests.\(UUID().uuidString)"
    return UserDefaults(suiteName: name)!
  }
}
