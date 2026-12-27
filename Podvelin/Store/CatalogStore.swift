import Foundation
import SwiftData

/// A show's stored episodes, as a feed refresh compares them.
struct EpisodeArchive: Sendable {
  var episodes: [PodcastEpisode] = []
  /// Stored episodes the publisher stopped listing.
  var unlisted: Set<String> = []
  /// The unlisted episodes you've saved, played, or otherwise used, which stay.
  var kept: Set<String> = []
}

/// A feed response's validators and the address it was requested at.
struct FeedValidation: Sendable {
  let fetchedAt: Date
  let etag: String?
  let lastModified: String?
  let requestedURL: URL
}

/// What a parsed feed changes in its stored show, worked out off the main thread against
/// the episodes stored when the feed was requested.
struct FeedUpdate: Sendable {
  let show: PodcastShow
  let added: [PodcastEpisode]
  let changed: [PodcastEpisode]
  /// Stored episodes the feed no longer lists, but for those already kept without it.
  let missing: [String]
  let validation: FeedValidation

  init(_ feed: PodcastFeed, comparedWith archive: EpisodeArchive, validation: FeedValidation) {
    let stored = Dictionary(
      archive.episodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    show = feed.show
    added = feed.episodes.filter { stored[$0.id] == nil }
    changed = feed.episodes.filter { episode in
      guard let previous = stored[episode.id] else { return false }
      return previous != episode || archive.unlisted.contains(episode.id)
    }
    let listed = Set(feed.episodes.map(\.id))
    missing = stored.keys.filter { !listed.contains($0) && !archive.kept.contains($0) }
    self.validation = validation
  }

  /// Whether the feed adds, changes, or drops stored episodes.
  var changesEpisodes: Bool { !added.isEmpty || !changed.isEmpty || !missing.isEmpty }
}

/// Reads the catalog, and adds episodes to it, off the main thread. Each call has a context of
/// its own, so it sees what the main context saved before it. A `@ModelActor` would run its work
/// on the thread that calls it, which can be the main thread.
actor BackgroundCatalog {
  struct Validators: Sendable {
    let fetchedAt: Date?
    let etag: String?
    let lastModified: String?
  }

  /// Episodes added per save. Each save has every list on screen read its episodes again, and
  /// one that takes long holds up the main context's saves.
  private static let batchSize = 200
  /// More matches than this are common enough that the latest few are soon found.
  private static let commonMatches = 200

  private let container: ModelContainer

  init(modelContainer: ModelContainer) {
    container = modelContainer
  }

  private var records: CatalogRecords { CatalogRecords(makeContext()) }

  private func makeContext() -> ModelContext {
    let context = ModelContext(container)
    context.autosaveEnabled = false
    return context
  }

  /// The stored identity for a show found in the directory or entered by address. A show
  /// opened at an address the publisher moved belongs to the show already stored at the
  /// address it moved to.
  func identifier(for show: PodcastShow, resolvedURL: URL? = nil) -> String {
    records.identifier(for: show, resolvedURL: resolvedURL)
  }

  /// Directory metadata combined with what the show's feed provided.
  func resolved(_ source: PodcastShow) -> PodcastShow {
    records.resolved(source)
  }

  func validators(for id: String) -> Validators? {
    records.show(id: id).map {
      Validators(fetchedAt: $0.fetchedAt, etag: $0.etag, lastModified: $0.lastModified)
    }
  }

  /// Every stored episode of a show, so a refresh keeps their identities.
  func archive(of id: String) -> EpisodeArchive {
    let episodes = (try? makeContext().fetch(Episode.stored(of: id))) ?? []
    let unlisted = episodes.filter { !$0.isListedInFeed }
    return EpisodeArchive(
      episodes: episodes.map(\.metadata), unlisted: Set(unlisted.map(\.id)),
      kept: Set(unlisted.lazy.filter(\.hasUserState).map(\.id)))
  }

  /// Whether the store already holds all that a feed gives, as when a publisher sends a feed
  /// again that hasn't changed.
  func holds(_ update: FeedUpdate) -> Bool {
    let context = makeContext()
    let records = CatalogRecords(context)
    guard !update.changesEpisodes, let show = records.show(id: update.show.id),
      show.fetchedAt != nil, show.etag == update.validation.etag,
      show.lastModified == update.validation.lastModified
    else { return false }
    // Tried in this context, which isn't saved.
    records.update(show, from: update)
    return !context.hasChanges
  }

  /// Adds a show's new episodes, whose records nothing else has yet.
  func add(_ episodes: [PodcastEpisode], to showID: String) async throws {
    for start in stride(from: 0, to: episodes.count, by: Self.batchSize) {
      try Task.checkCancellation()
      let batch = episodes[start..<min(start + Self.batchSize, episodes.count)]
      let context = makeContext()
      // A show that's gone has no use for them.
      guard let show = context.first(Show.withID(showID)) else { throw CancellationError() }
      let stored = Set(try context.fetch(Episode.withIDs(batch.map(\.id))).map(\.id))
      for metadata in batch where !stored.contains(metadata.id) {
        context.insert(Episode(metadata, show: show))
      }
      try context.save()
      await Task.yield()
    }
  }

  func read<Value: Sendable>(
    _ reading: @Sendable (ModelContext) throws -> Value
  ) throws -> Value {
    try reading(makeContext())
  }

  /// Stored shows whose title or author contains a term, followed ones first.
  func shows(matching term: String) -> [PodcastShow] {
    var descriptor = FetchDescriptor<Show>(
      predicate: #Predicate {
        $0.title.localizedStandardContains(term) || $0.author.localizedStandardContains(term)
      },
      sortBy: [
        SortDescriptor(\.followedAt, order: .reverse),
        SortDescriptor(\.lastOpenedAt, order: .reverse),
      ])
    descriptor.fetchLimit = 35
    let shows = (try? makeContext().fetch(descriptor)) ?? []
    return shows.filter { !$0.isPlaceholder }.map(\.metadata)
  }

  /// Stored episodes whose title contains a term, most recent first.
  func episodes(titled term: String, limit: Int = 24) throws -> [String] {
    let context = makeContext()
    var matching = FetchDescriptor<Episode>(
      predicate: #Predicate { $0.title.localizedStandardContains(term) })
    // Titles are read as they're stored. Reading them all by date, as when few match, takes ten
    // times as long the first time, since that's all over the store.
    matching.fetchLimit = Self.commonMatches
    var episodes = try context.fetch(matching)
    if episodes.count == Self.commonMatches {
      matching.sortBy = [SortDescriptor(\.publishedAt, order: .reverse)]
      matching.fetchLimit = limit
      episodes = try context.fetch(matching)
    }
    return episodes.sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }
      .prefix(limit).map(\.id)
  }

  /// Unfollowed shows beyond the most recently opened ones, without settings of their own or an
  /// episode in use.
  func unusedShows(beyond count: Int, referenced: Set<String>) throws -> [String] {
    var unfollowed = FetchDescriptor<Show>(
      predicate: #Predicate { $0.followedAt == nil },
      sortBy: [SortDescriptor(\.lastOpenedAt, order: .reverse)])
    unfollowed.fetchOffset = count
    let context = makeContext()
    return try context.fetch(unfollowed).filter { show in
      try !show.hasOwnSettings
        && !context.fetch(Episode.stored(of: show.id)).contains {
          $0.hasUserState || referenced.contains($0.id)
        }
    }.map(\.id)
  }
}

/// Writes publisher metadata in the main context, where the library, player, and downloads
/// record follows, saves, and progress. A second context saving the same records would
/// write back every value it had read, undoing a change made meanwhile, and would decide
/// which episodes to keep from what it read earlier. Feeds are fetched, parsed, and compared
/// off the main thread, and new episodes are added there; only changes to records already
/// stored are made here, a batch at a time.
@MainActor
final class CatalogStore {
  /// Unfollowed shows that were opened recently stay available offline.
  private static let retainedShows = 96
  /// Episodes written per step, so a large feed doesn't hold up the main thread.
  private static let batchSize = 50

  nonisolated let background: BackgroundCatalog
  private let context: ModelContext
  private let referencedEpisodeIDs: () -> Set<String>
  /// Told a show's identifier when a feed changes its episodes or their order, so what plays
  /// after them can follow.
  var onEpisodesChange: ((String) -> Void)?

  init(context: ModelContext, referencedEpisodeIDs: @escaping () -> Set<String> = { [] }) {
    background = BackgroundCatalog(modelContainer: context.container)
    self.context = context
    self.referencedEpisodeIDs = referencedEpisodeIDs
  }

  /// Makes sure a show opened from search exists before its feed loads.
  func open(_ source: PodcastShow) throws -> String {
    let records = CatalogRecords(context)
    let show = records.resolved(source)
    let stored = records.show(id: show.id) ?? records.insert(show)
    stored.lastOpenedAt = .now
    if stored.directoryID == nil, let directory = show.directoryID {
      stored.directoryID = directory
    }
    if stored.artworkURL == nil, let artwork = show.artworkURL { stored.artworkURL = artwork }
    try context.save()
    return show.id
  }

  /// Records what came with a feed the publisher reports unchanged, and the address the
  /// request ended at after any permanent redirect.
  func recordValidation(
    for id: String, at date: Date, etag: String?, lastModified: String?, address: URL
  ) throws {
    let records = CatalogRecords(context)
    guard let show = records.show(id: id) else { return }
    show.fetchedAt = date
    if let etag { show.etag = etag }
    if let lastModified { show.lastModified = lastModified }
    if show.feedURL != address {
      show.feedURL = address
      records.addAlias(for: address, to: id, replacing: false)
    }
    try context.save()
  }

  /// Applies a parsed feed's changes. Episodes the publisher no longer lists are kept while
  /// anything refers to them and removed otherwise, judged when each batch is written.
  ///
  /// Returns nil once applied. When another stored show already holds the feed, as when two
  /// addresses of a moved feed load at once, it applies nothing and returns that show's
  /// identifier, so the feed can be compared with that show's episodes instead.
  func apply(_ update: FeedUpdate) async throws -> String? {
    let records = CatalogRecords(context)
    let owner = records.identifier(for: update.show, resolvedURL: nil)
    guard owner == update.show.id else { return owner }
    let show = records.show(id: owner) ?? records.insert(update.show)
    // A serial show's episodes play in sequence.
    let reorders = show.isSerial != update.show.isSerial
    records.update(show, from: update)
    try context.save()

    try await background.add(update.added, to: owner)
    try await inBatches(update.changed) { batch in
      let metadata = Dictionary(batch.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      for episode in try context.fetch(Episode.withIDs(metadata.keys)) {
        if let latest = metadata[episode.id] { episode.update(from: latest) }
      }
    }
    try await inBatches(update.missing) { batch in
      let referenced = referencedEpisodeIDs()
      for episode in try context.fetch(Episode.withIDs(batch)) {
        if episode.hasUserState || referenced.contains(episode.id) {
          if episode.isListedInFeed { episode.isListedInFeed = false }
        } else {
          context.delete(episode)
        }
      }
    }
    // Last, so a refresh that stops part way requests the whole feed again.
    show.fetchedAt = update.validation.fetchedAt
    show.etag = update.validation.etag
    show.lastModified = update.validation.lastModified
    try context.save()
    if reorders || update.changesEpisodes { onEpisodesChange?(show.id) }
    return nil
  }

  /// Removes unfollowed shows beyond the most recently opened ones, unless one has settings
  /// of its own or an episode still in use.
  func prune() async throws {
    let unused = try await background.unusedShows(
      beyond: Self.retainedShows, referenced: referencedEpisodeIDs())
    for id in unused {
      // It may have come into use meanwhile.
      let referenced = referencedEpisodeIDs()
      let episodes = try context.fetch(Episode.stored(of: id))
      guard let show = context.first(Show.withID(id)), !show.isFollowed, !show.hasOwnSettings,
        !episodes.contains(where: { $0.hasUserState || referenced.contains($0.id) })
      else { continue }
      for episode in episodes { context.delete(episode) }
      context.delete(show)
      try context.save()
      await Task.yield()
    }
  }

  /// Writes and saves a batch at a time, letting other work on the main thread run between
  /// them.
  private func inBatches<Element>(
    _ elements: [Element], _ write: (ArraySlice<Element>) throws -> Void
  ) async throws {
    for start in stride(from: 0, to: elements.count, by: Self.batchSize) {
      try Task.checkCancellation()
      try write(elements[start..<min(start + Self.batchSize, elements.count)])
      if context.hasChanges { try context.save() }
      await Task.yield()
    }
  }
}

/// Show and feed address lookups in one context.
private struct CatalogRecords {
  let context: ModelContext

  init(_ context: ModelContext) {
    self.context = context
  }

  func show(id: String) -> Show? {
    context.first(Show.withID(id))
  }

  /// Stores a show, counting it as opened so the catalog keeps it while it's likely in use,
  /// as when an episode search stores the shows of its results.
  func insert(_ metadata: PodcastShow) -> Show {
    let show = Show(metadata)
    show.lastOpenedAt = .now
    context.insert(show)
    return show
  }

  /// A stored show keeps its identity once it has anything of its own. Otherwise the address
  /// the feed ends at, then the address it was opened with, may already belong to a show.
  func identifier(for show: PodcastShow, resolvedURL: URL?) -> String {
    if let stored = self.show(id: show.id), !stored.isPlaceholder { return show.id }
    for url in [resolvedURL, show.feedURL].compactMap(\.self) {
      if let id = alias(for: url) { return id }
    }
    return show.id
  }

  func resolved(_ source: PodcastShow) -> PodcastShow {
    let id = identifier(for: source, resolvedURL: nil)
    guard let stored = show(id: id) else {
      return PodcastShow(
        id: id, title: source.title, author: source.author, summary: source.summary,
        feedURL: source.feedURL, artworkURL: source.artworkURL, websiteURL: source.websiteURL,
        directoryID: source.directoryID, isSerial: source.isSerial, language: source.language)
    }
    return PodcastShow(
      id: id, title: stored.title, author: stored.author, summary: stored.summary,
      feedURL: stored.feedURL,
      artworkURL: stored.artworkURL ?? source.artworkURL, websiteURL: stored.websiteURL,
      directoryID: stored.directoryID ?? source.directoryID, isSerial: stored.isSerial,
      language: stored.language)
  }

  /// Brings a show up to date with its feed.
  func update(_ show: Show, from update: FeedUpdate) {
    show.update(from: update.show)
    addAlias(for: update.validation.requestedURL, to: show.id, replacing: true)
    addAlias(for: show.feedURL, to: show.id, replacing: false)
  }

  func addAlias(for url: URL, to id: String, replacing: Bool) {
    if let alias = context.first(FeedAlias.of(url)) {
      if replacing, alias.showID != id { alias.showID = id }
    } else {
      context.insert(FeedAlias(digest: PodcastURL.digest(url.absoluteString), showID: id))
    }
  }

  private func alias(for url: URL) -> String? {
    context.first(FeedAlias.of(url))?.showID
  }
}
