import Foundation
import SwiftData

/// A show's stored episodes, as a feed refresh compares them.
struct EpisodeArchive: Sendable {
  var episodes: [PodcastEpisode] = []
  /// Stored episodes the publisher stopped listing.
  var unlisted: Set<String> = []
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
  /// Stored episodes the feed no longer lists.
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
    missing = stored.keys.filter { !listed.contains($0) }
    self.validation = validation
  }

  /// Whether the feed adds, changes, or drops stored episodes.
  var changesEpisodes: Bool { !added.isEmpty || !changed.isEmpty || !missing.isEmpty }
}

/// Reads the catalog off the main thread. Each call reads in a context of its own, so it
/// sees what the main context saved before it. A `@ModelActor` would run its work on the
/// thread that calls it, which can be the main thread.
actor BackgroundCatalog {
  struct Validators: Sendable {
    let fetchedAt: Date?
    let etag: String?
    let lastModified: String?
  }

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
    guard let episodes = records.show(id: id)?.episodes else { return EpisodeArchive() }
    return EpisodeArchive(
      episodes: episodes.map(\.metadata),
      unlisted: Set(episodes.lazy.filter { !$0.isListedInFeed }.map(\.id)))
  }

  func read<Value: Sendable>(
    _ reading: @Sendable (ModelContext) throws -> Value
  ) throws -> Value {
    try reading(makeContext())
  }
}

/// Writes publisher metadata in the main context, where the library, player, and downloads
/// record follows, saves, and progress. A second context saving the same records would
/// write back every value it had read, undoing a change made meanwhile, and would decide
/// which episodes to keep from what it read earlier. Feeds are fetched, parsed, and compared
/// off the main thread; only their changes are applied here, a batch at a time.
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

  /// Records a feed the publisher reports unchanged, at the address the request ended at
  /// after any permanent redirect.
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

  /// Applies a parsed feed's changes and saves them together. Episodes the publisher no
  /// longer lists are kept while anything refers to them and removed otherwise, judged when
  /// each batch is written.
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
    show.update(from: update.show)
    records.addAlias(for: update.validation.requestedURL, to: show.id, replacing: true)
    records.addAlias(for: show.feedURL, to: show.id, replacing: false)
    try context.save()

    try await inBatches(update.added) { batch in
      let stored = Set(try episodes(batch.map(\.id)).map(\.id))
      for metadata in batch where !stored.contains(metadata.id) {
        context.insert(Episode(metadata, show: show))
      }
    }
    try await inBatches(update.changed) { batch in
      let metadata = Dictionary(batch.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      for episode in try episodes(metadata.keys) {
        if let latest = metadata[episode.id] { episode.update(from: latest) }
      }
    }
    try await inBatches(update.missing) { batch in
      let referenced = referencedEpisodeIDs()
      for episode in try episodes(batch) {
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
  func prune() throws {
    var unfollowed = FetchDescriptor<Show>(
      predicate: #Predicate { $0.followedAt == nil },
      sortBy: [SortDescriptor(\.lastOpenedAt, order: .reverse)])
    unfollowed.fetchOffset = Self.retainedShows
    let referenced = referencedEpisodeIDs()
    var removed = false
    for show in try context.fetch(unfollowed)
    where !show.hasOwnSettings
      && !show.episodes.contains(where: { $0.hasUserState || referenced.contains($0.id) })
    {
      context.delete(show)
      removed = true
    }
    if removed { try context.save() }
  }

  /// Writes a batch at a time, letting other work on the main thread run between them. A
  /// save per batch would cost more than the batch itself.
  private func inBatches<Element>(
    _ elements: [Element], _ write: (ArraySlice<Element>) throws -> Void
  ) async throws {
    for start in stride(from: 0, to: elements.count, by: Self.batchSize) {
      try Task.checkCancellation()
      try write(elements[start..<min(start + Self.batchSize, elements.count)])
      await Task.yield()
    }
  }

  private func episodes(_ ids: some Sequence<String>) throws -> [Episode] {
    let ids = Set(ids)
    return try context.fetch(
      FetchDescriptor<Episode>(predicate: #Predicate { ids.contains($0.id) }))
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
