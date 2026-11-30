import Foundation

final class FeedCache {
  struct Entry: Codable, Sendable {
    let version: Int
    let feed: PodcastFeed
    var fetchedAt: Date
    var etag: String?
    var lastModified: String?

    init(feed: PodcastFeed, fetchedAt: Date, etag: String?, lastModified: String?) {
      version = 1
      self.feed = feed
      self.fetchedAt = fetchedAt
      self.etag = etag
      self.lastModified = lastModified
    }
  }

  private struct Validators: Codable {
    let etag: String?
    let lastModified: String?
  }

  private struct Index: Codable {
    var version = 1
    var shows: [PodcastShow.ID: PodcastShow] = [:]
    var fetchedAt: [PodcastShow.ID: Date] = [:]
    var revalidated: [PodcastShow.ID: Validators]?
  }

  private struct Identities: Codable, Equatable {
    var version = 1
    var aliases: [String: PodcastShow.ID] = [:]
    var locations: [PodcastShow.ID: URL] = [:]
  }

  private let directory: URL
  private let identityDirectory: URL
  private lazy var index: Index = readIndex()
  private lazy var identities: Identities = readIdentities()
  private var retained: [PodcastShow.ID: Entry] = [:]

  init(directory: URL, identityDirectory: URL?) {
    self.directory = directory
    self.identityDirectory = identityDirectory ?? directory
  }

  var recentFeedIDs: [PodcastShow.ID] {
    index.fetchedAt.sorted { $0.value > $1.value }.map(\.key)
  }

  var knownShows: [PodcastShow] { recentFeedIDs.compactMap { index.shows[$0] } }

  func entry(for id: PodcastShow.ID) -> Entry? {
    if let feed = retained[id] { return feed }
    guard var entry = decode(Entry.self, at: entryURL(for: id)), entry.version == 1 else {
      return nil
    }
    if let lastCheck = index.fetchedAt[id], lastCheck >= entry.fetchedAt {
      entry.fetchedAt = lastCheck
      if let validators = index.revalidated?[id] {
        entry.etag = validators.etag
        entry.lastModified = validators.lastModified
      }
    }
    retain(entry)
    return entry
  }

  func identifier(for show: PodcastShow, resolvedURL: URL? = nil) -> PodcastShow.ID {
    if identities.locations[show.id] != nil { return show.id }
    let url = resolvedURL ?? show.feedURL
    return identities.aliases[PodcastURL.digest(url.absoluteString)] ?? show.id
  }

  func updatedMetadata(_ source: PodcastShow) -> PodcastShow {
    let id = identifier(for: source)
    if let cached = index.shows[id] { return updatedMetadata(source, canonical: cached) }
    let url = identities.locations[id] ?? source.feedURL
    return PodcastShow(
      id: id, title: source.title, author: source.author, summary: source.summary, feedURL: url,
      artworkURL: source.artworkURL, websiteURL: source.websiteURL, directoryID: source.directoryID,
      isSerial: source.isSerial)
  }

  func updatedMetadata(_ source: PodcastShow, canonical: PodcastShow) -> PodcastShow {
    var show = canonical
    show.directoryID = show.directoryID ?? source.directoryID
    show.artworkURL = show.artworkURL ?? source.artworkURL
    if show.author.isEmpty, !source.author.isEmpty {
      show = PodcastShow(
        id: show.id, title: show.title, author: source.author, summary: show.summary,
        feedURL: show.feedURL,
        artworkURL: show.artworkURL, websiteURL: show.websiteURL, directoryID: show.directoryID,
        isSerial: show.isSerial)
    }
    return show
  }

  func updatedFeed(_ feed: PodcastFeed, with source: PodcastShow) -> PodcastFeed {
    PodcastFeed(show: updatedMetadata(source, canonical: feed.show), episodes: feed.episodes)
  }

  func store(_ entry: Entry, alias url: URL) {
    let show = entry.feed.show
    retain(entry)
    index.shows[show.id] = show
    index.fetchedAt[show.id] = entry.fetchedAt
    index.revalidated?.removeValue(forKey: show.id)
    var updatedIdentities = identities
    updatedIdentities.aliases[PodcastURL.digest(url.absoluteString)] = show.id
    let canonicalKey = PodcastURL.digest(show.feedURL.absoluteString)
    if updatedIdentities.aliases[canonicalKey] == nil {
      updatedIdentities.aliases[canonicalKey] = show.id
    }
    updatedIdentities.locations[show.id] = show.feedURL
    if updatedIdentities != identities {
      identities = updatedIdentities
      write(identities, to: identityURL)
    }
    write(entry, to: entryURL(for: show.id))
    pruneEntries()
    write(index, to: indexURL)
  }

  func storeValidation(_ entry: Entry) {
    let id = entry.feed.show.id
    retain(entry)
    index.fetchedAt[id] = entry.fetchedAt
    index.revalidated = index.revalidated ?? [:]
    index.revalidated?[id] = Validators(etag: entry.etag, lastModified: entry.lastModified)
    write(index, to: indexURL)
  }

  private func readIndex() -> Index {
    guard let index = decode(Index.self, at: indexURL), index.version == 1 else { return Index() }
    return index
  }

  private func readIdentities() -> Identities {
    guard let stored = decode(Identities.self, at: identityURL), stored.version == 1 else {
      return Identities()
    }
    return stored
  }

  private var indexURL: URL {
    directory.appending(path: "Catalog.json", directoryHint: .notDirectory)
  }
  private var identityURL: URL {
    identityDirectory.appending(path: "CatalogIdentities.json", directoryHint: .notDirectory)
  }

  private func entryURL(for id: PodcastShow.ID) -> URL {
    directory.appending(path: PodcastURL.digest(id) + ".json", directoryHint: .notDirectory)
  }

  private func retain(_ entry: Entry) {
    let id = entry.feed.show.id
    if retained[id] == nil, retained.count >= 12,
      let oldest = retained.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })
    {
      retained.removeValue(forKey: oldest.key)
    }
    retained[id] = entry
  }

  private func pruneEntries() {
    guard index.fetchedAt.count > 96 else { return }
    for id in recentFeedIDs.dropFirst(96) {
      retained.removeValue(forKey: id)
      index.fetchedAt.removeValue(forKey: id)
      index.revalidated?.removeValue(forKey: id)
      index.shows.removeValue(forKey: id)
      try? FileManager.default.removeItem(at: entryURL(for: id))
    }
  }

  private func decode<Value: Decodable>(_ type: Value.Type, at url: URL) -> Value? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(type, from: data)
  }

  private func write<Value: Encodable>(_ value: Value, to url: URL) {
    try? FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? JSONEncoder().encode(value).write(to: url, options: .atomic)
  }
}
