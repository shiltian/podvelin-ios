import Foundation
import SwiftData

/// Writes publisher metadata into the store off the main actor. User state on the same
/// records, such as follows, saves, and progress, is edited on the main context; the two
/// touch different properties.
@ModelActor
actor CatalogStore {
  struct Validators: Sendable {
    let fetchedAt: Date?
    let etag: String?
    let lastModified: String?
  }

  /// Unfollowed shows that were opened recently stay available offline.
  private static let retainedShows = 96

  /// The stored identity for a show found in the directory or entered by address,
  /// following redirects the publisher made permanent.
  func identifier(for show: PodcastShow, resolvedURL: URL? = nil) -> String {
    if storedShow(id: show.id) != nil { return show.id }
    let digest = PodcastURL.digest((resolvedURL ?? show.feedURL).absoluteString)
    var descriptor = FetchDescriptor<FeedAlias>(predicate: #Predicate { $0.digest == digest })
    descriptor.fetchLimit = 1
    return (try? modelContext.fetch(descriptor).first?.showID) ?? show.id
  }

  /// Directory metadata combined with what the show's feed provided.
  func resolved(_ source: PodcastShow) -> PodcastShow {
    let id = identifier(for: source)
    guard let stored = storedShow(id: id)?.metadata else {
      return PodcastShow(
        id: id, title: source.title, author: source.author, summary: source.summary,
        feedURL: source.feedURL, artworkURL: source.artworkURL, websiteURL: source.websiteURL,
        directoryID: source.directoryID, isSerial: source.isSerial)
    }
    var show = stored
    show.directoryID = show.directoryID ?? source.directoryID
    show.artworkURL = show.artworkURL ?? source.artworkURL
    return show
  }

  func validators(for id: String) -> Validators? {
    storedShow(id: id).map {
      Validators(fetchedAt: $0.fetchedAt, etag: $0.etag, lastModified: $0.lastModified)
    }
  }

  /// Every stored episode of a show, so a refresh keeps their identities.
  func knownEpisodes(for id: String) -> [PodcastEpisode] {
    storedShow(id: id)?.episodes.map(\.metadata) ?? []
  }

  /// Makes sure a show opened from search exists before its feed loads.
  func open(_ source: PodcastShow) throws -> String {
    let show = resolved(source)
    let stored = storedShow(id: show.id) ?? insert(show)
    stored.lastOpenedAt = .now
    if stored.directoryID == nil, let directory = show.directoryID {
      stored.directoryID = directory
    }
    if stored.artworkURL == nil, let artwork = show.artworkURL { stored.artworkURL = artwork }
    try modelContext.save()
    return show.id
  }

  func recordValidation(for id: String, at date: Date, etag: String?, lastModified: String?) throws
  {
    guard let show = storedShow(id: id) else { return }
    show.fetchedAt = date
    if let etag { show.etag = etag }
    if let lastModified { show.lastModified = lastModified }
    try modelContext.save()
  }

  /// Applies a parsed feed. Episodes the publisher no longer lists are kept while anything
  /// refers to them and removed otherwise.
  func store(
    _ feed: PodcastFeed, fetchedAt: Date, etag: String?, lastModified: String?,
    requestedURL: URL, referenced: Set<String>
  ) throws {
    let show = storedShow(id: feed.show.id) ?? insert(feed.show)
    show.update(from: feed.show)
    show.fetchedAt = fetchedAt
    show.etag = etag
    show.lastModified = lastModified
    addAlias(PodcastURL.digest(requestedURL.absoluteString), for: show.id, replacing: true)
    addAlias(PodcastURL.digest(show.feedURL.absoluteString), for: show.id, replacing: false)

    var existing = Dictionary(
      show.episodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    for metadata in feed.episodes {
      if let episode = existing.removeValue(forKey: metadata.id) {
        episode.update(from: metadata)
      } else {
        modelContext.insert(Episode(metadata, show: show))
      }
    }
    for episode in existing.values {
      if episode.hasUserState || referenced.contains(episode.id) {
        if episode.isListedInFeed { episode.isListedInFeed = false }
      } else {
        modelContext.delete(episode)
      }
    }
    try modelContext.save()
  }

  /// Removes unfollowed shows beyond the most recently opened ones, unless one of their
  /// episodes is still in use.
  func prune(keeping referenced: Set<String>) throws {
    let unfollowed = FetchDescriptor<Show>(
      predicate: #Predicate { $0.followedAt == nil },
      sortBy: [SortDescriptor(\.lastOpenedAt, order: .reverse)])
    let shows = try modelContext.fetch(unfollowed)
    var removed = false
    for show in shows.dropFirst(Self.retainedShows)
    where !show.episodes.contains(where: { $0.hasUserState || referenced.contains($0.id) }) {
      modelContext.delete(show)
      removed = true
    }
    if removed { try modelContext.save() }
  }

  private func storedShow(id: String) -> Show? {
    var descriptor = FetchDescriptor<Show>(predicate: #Predicate { $0.id == id })
    descriptor.fetchLimit = 1
    return try? modelContext.fetch(descriptor).first
  }

  private func insert(_ metadata: PodcastShow) -> Show {
    let show = Show(metadata)
    modelContext.insert(show)
    return show
  }

  private func addAlias(_ digest: String, for id: String, replacing: Bool) {
    var descriptor = FetchDescriptor<FeedAlias>(predicate: #Predicate { $0.digest == digest })
    descriptor.fetchLimit = 1
    if let alias = try? modelContext.fetch(descriptor).first {
      if replacing, alias.showID != id { alias.showID = id }
    } else {
      modelContext.insert(FeedAlias(digest: digest, showID: id))
    }
  }
}
