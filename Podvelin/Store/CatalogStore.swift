import Foundation
import SwiftData

/// Writes publisher metadata into the store off the main thread. User state on the same
/// records, such as follows, saves, and progress, is edited on the main context; the two
/// touch different properties.
///
/// Each call works in a context of its own on this actor, so it reads what the main context
/// saved since the previous call. A `@ModelActor` would run its work on the thread that
/// calls it, which can be the main thread.
actor CatalogStore {
  struct Validators: Sendable {
    let fetchedAt: Date?
    let etag: String?
    let lastModified: String?
  }

  /// Unfollowed shows that were opened recently stay available offline.
  private static let retainedShows = 96

  private let container: ModelContainer

  init(modelContainer: ModelContainer) {
    container = modelContainer
  }

  /// The stored identity for a show found in the directory or entered by address. A show
  /// opened at an address the publisher moved belongs to the show already stored at the
  /// address it moved to.
  func identifier(for show: PodcastShow, resolvedURL: URL? = nil) -> String {
    Writer(container).identifier(for: show, resolvedURL: resolvedURL)
  }

  /// Directory metadata combined with what the show's feed provided.
  func resolved(_ source: PodcastShow) -> PodcastShow {
    Writer(container).resolved(source)
  }

  func validators(for id: String) -> Validators? {
    Writer(container).show(id: id).map {
      Validators(fetchedAt: $0.fetchedAt, etag: $0.etag, lastModified: $0.lastModified)
    }
  }

  /// Every stored episode of a show, so a refresh keeps their identities.
  func knownEpisodes(for id: String) -> [PodcastEpisode] {
    Writer(container).show(id: id)?.episodes.map(\.metadata) ?? []
  }

  /// Makes sure a show opened from search exists before its feed loads.
  func open(_ source: PodcastShow) throws -> String {
    let writer = Writer(container)
    let show = writer.resolved(source)
    let stored = writer.show(id: show.id) ?? writer.insert(show)
    stored.lastOpenedAt = .now
    if stored.directoryID == nil, let directory = show.directoryID {
      stored.directoryID = directory
    }
    if stored.artworkURL == nil, let artwork = show.artworkURL { stored.artworkURL = artwork }
    try writer.context.save()
    return show.id
  }

  func recordValidation(for id: String, at date: Date, etag: String?, lastModified: String?) throws
  {
    let writer = Writer(container)
    guard let show = writer.show(id: id) else { return }
    show.fetchedAt = date
    if let etag { show.etag = etag }
    if let lastModified { show.lastModified = lastModified }
    try writer.context.save()
  }

  /// Applies a parsed feed. Episodes the publisher no longer lists are kept while anything
  /// refers to them and removed otherwise.
  func store(
    _ feed: PodcastFeed, fetchedAt: Date, etag: String?, lastModified: String?,
    requestedURL: URL, referenced: Set<String>
  ) throws {
    let writer = Writer(container)
    let show = writer.show(id: feed.show.id) ?? writer.insert(feed.show)
    show.update(from: feed.show)
    show.fetchedAt = fetchedAt
    show.etag = etag
    show.lastModified = lastModified
    writer.addAlias(PodcastURL.digest(requestedURL.absoluteString), for: show.id, replacing: true)
    writer.addAlias(PodcastURL.digest(show.feedURL.absoluteString), for: show.id, replacing: false)

    var existing = Dictionary(
      show.episodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    for metadata in feed.episodes {
      if let episode = existing.removeValue(forKey: metadata.id) {
        episode.update(from: metadata)
      } else {
        writer.context.insert(Episode(metadata, show: show))
      }
    }
    for episode in existing.values {
      if episode.hasUserState || referenced.contains(episode.id) {
        if episode.isListedInFeed { episode.isListedInFeed = false }
      } else {
        writer.context.delete(episode)
      }
    }
    try writer.context.save()
  }

  /// Removes unfollowed shows beyond the most recently opened ones, unless one of their
  /// episodes is still in use.
  func prune(keeping referenced: Set<String>) throws {
    let writer = Writer(container)
    let unfollowed = FetchDescriptor<Show>(
      predicate: #Predicate { $0.followedAt == nil },
      sortBy: [SortDescriptor(\.lastOpenedAt, order: .reverse)])
    let shows = try writer.context.fetch(unfollowed)
    var removed = false
    for show in shows.dropFirst(Self.retainedShows)
    where !show.episodes.contains(where: { $0.hasUserState || referenced.contains($0.id) }) {
      writer.context.delete(show)
      removed = true
    }
    if removed { try writer.context.save() }
  }
}

/// One call's view of the store. It lives only for the call that made it.
private struct Writer {
  let context: ModelContext

  init(_ container: ModelContainer) {
    context = ModelContext(container)
    context.autosaveEnabled = false
  }

  func show(id: String) -> Show? {
    var descriptor = FetchDescriptor<Show>(predicate: #Predicate { $0.id == id })
    descriptor.fetchLimit = 1
    return try? context.fetch(descriptor).first
  }

  func insert(_ metadata: PodcastShow) -> Show {
    let show = Show(metadata)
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

  private func alias(for url: URL) -> String? {
    let digest = PodcastURL.digest(url.absoluteString)
    var descriptor = FetchDescriptor<FeedAlias>(predicate: #Predicate { $0.digest == digest })
    descriptor.fetchLimit = 1
    return try? context.fetch(descriptor).first?.showID
  }

  func resolved(_ source: PodcastShow) -> PodcastShow {
    let id = identifier(for: source, resolvedURL: nil)
    guard let stored = show(id: id) else {
      return PodcastShow(
        id: id, title: source.title, author: source.author, summary: source.summary,
        feedURL: source.feedURL, artworkURL: source.artworkURL, websiteURL: source.websiteURL,
        directoryID: source.directoryID, isSerial: source.isSerial)
    }
    // A show whose feed never loaded can hold a stand-in address, such as a show imported
    // without its feed. The address it's opened with replaces it.
    return PodcastShow(
      id: id, title: stored.title, author: stored.author, summary: stored.summary,
      feedURL: stored.fetchedAt == nil ? source.feedURL : stored.feedURL,
      artworkURL: stored.artworkURL ?? source.artworkURL, websiteURL: stored.websiteURL,
      directoryID: stored.directoryID ?? source.directoryID, isSerial: stored.isSerial)
  }

  func addAlias(_ digest: String, for id: String, replacing: Bool) {
    var descriptor = FetchDescriptor<FeedAlias>(predicate: #Predicate { $0.digest == digest })
    descriptor.fetchLimit = 1
    if let alias = try? context.fetch(descriptor).first {
      if replacing, alias.showID != id { alias.showID = id }
    } else {
      context.insert(FeedAlias(digest: digest, showID: id))
    }
  }
}
