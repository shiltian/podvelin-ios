import Foundation
import OSLog
import SwiftData

/// Moves data from the JSON files earlier versions wrote into the store, once. The files
/// are renamed afterwards and kept as a backup.
@MainActor
enum LegacyImport {
  private nonisolated static let log = Logger(category: "LegacyImport")
  private static let importedSuffix = ".imported"

  struct Locations {
    var library: URL
    var playback: URL
    var playbackCheckpoint: URL
    var downloads: URL
    var identities: URL
    var catalogIndex: URL
    var catalogEntries: URL

    static var standard: Locations {
      let support = URL.applicationSupportDirectory.appending(path: "Podvelin")
      let playback = URL.applicationSupportDirectory.appending(path: "Playback")
      let caches = URL.cachesDirectory.appending(path: "Podvelin")
      return Locations(
        library: support.appending(path: "Library.json"),
        playback: playback.appending(path: "state.json"),
        playbackCheckpoint: playback.appending(path: "checkpoint.json"),
        downloads: support.appending(path: "Downloads/downloads.json"),
        identities: support.appending(path: "CatalogIdentities.json"),
        catalogIndex: caches.appending(path: "Catalog.json"),
        catalogEntries: caches)
    }

    fileprivate var importedFiles: [URL] {
      [library, playback, playbackCheckpoint, downloads, identities, catalogIndex]
    }
  }

  static func run(
    into context: ModelContext, preferences: AppPreferences, from locations: Locations = .standard
  ) {
    let library = decode(Legacy.Library.self, at: locations.library)
    let playback = decode(Legacy.PlaybackSnapshot.self, at: locations.playback)
    let downloads = decode(Legacy.DownloadIndex.self, at: locations.downloads)
    guard library != nil || playback != nil || downloads != nil else { return }
    let existing = (try? context.fetchCount(FetchDescriptor<Show>())) ?? 0
    guard existing == 0 else { return }

    if let library {
      preferences.migrateLibrary(
        downloads: library.downloadDefaults, showOrders: library.defaultShowOrders,
        playlistOrders: library.defaultPlaylistOrders ?? .manual)
    }
    if let state = playback?.state {
      preferences.migratePlayback(rate: state.rate ?? 1, gain: state.defaultGain ?? 0)
    }

    let identities = decode(Legacy.Identities.self, at: locations.identities)
    var importer = Importer(context: context, cachedFeeds: locations.catalogEntries)
    importer.knownShows(decode(Legacy.CatalogIndex.self, at: locations.catalogIndex)?.shows ?? [:])
    if let library {
      importer.importLibrary(library)
      importer.importCachedEpisodes(of: library.followedShowIDs ?? [])
    }
    if let playback {
      let checkpoint = decode(Legacy.Checkpoint.self, at: locations.playbackCheckpoint)
      importer.importPlayback(playback, checkpoint: checkpoint)
    }
    if let downloads { importer.importDownloads(downloads) }
    if let identities { importer.importAliases(identities.aliases) }
    importer.resolveMissingShows(feedAddresses: identities?.locations ?? [:])
    do {
      try context.save()
      for file in locations.importedFiles where FileManager.default.fileExists(atPath: file.path) {
        try? FileManager.default.moveItem(
          at: file, to: file.appendingPathExtension(String(importedSuffix.dropFirst())))
      }
    } catch {
      context.rollback()
      log.error("Could not import the earlier library: \(error.localizedDescription)")
    }
  }

  private nonisolated static func decode<Value: Decodable>(_ type: Value.Type, at url: URL)
    -> Value?
  {
    guard let data = try? Data(contentsOf: url) else { return nil }
    do {
      return try JSONDecoder().decode(type, from: data)
    } catch {
      log.error("Could not read \(url.lastPathComponent): \(error.localizedDescription)")
      return nil
    }
  }

  private struct Importer {
    let context: ModelContext
    /// The earlier feed cache. The system can purge it, so any feed may be missing.
    let cachedFeeds: URL
    private var showMetadata: [String: PodcastShow] = [:]
    private var shows: [String: Show] = [:]
    private var episodes: [String: Episode] = [:]
    /// Episodes whose show isn't known yet, by the show they came from.
    private var orphans: [String: (title: String, episodes: [Episode])] = [:]

    init(context: ModelContext, cachedFeeds: URL) {
      self.context = context
      self.cachedFeeds = cachedFeeds
    }

    mutating func knownShows(_ metadata: [String: PodcastShow]) {
      showMetadata.merge(metadata) { current, _ in current }
    }

    mutating func importLibrary(_ library: Legacy.Library) {
      showMetadata.merge(library.shows ?? [:]) { _, followed in followed }
      let now = Date.now
      for (index, id) in (library.followedShowIDs ?? []).enumerated() {
        guard let show = show(id: id) else { continue }
        show.followedAt =
          library.followedAt?[id] ?? now.addingTimeInterval(-Double(index))
        if let orders = library.showOrders?[id] {
          show.displayOrder = orders.display
          show.playbackOrder = orders.playback
        }
        if let settings = library.downloadSettings?[id] {
          show.automaticDownloads = settings.automatic
          show.removesPlayedDownloads = settings.removePlayed
          show.notifiesAfter = settings.notifyAfter
        }
      }
      let saved = library.savedEpisodeIDs ?? []
      for (index, id) in saved.enumerated() {
        guard let metadata = library.episodes?[id] else { continue }
        episode(metadata).savedAt = now.addingTimeInterval(-Double(index))
      }
      for (index, legacy) in (library.playlists ?? []).enumerated() {
        let playlist = Playlist(
          id: legacy.id, name: legacy.name, orders: legacy.orders,
          createdAt: now.addingTimeInterval(Double(index - (library.playlists?.count ?? 0))))
        context.insert(playlist)
        for (rank, item) in legacy.items.enumerated() {
          guard let metadata = library.episodes?[item.episodeID] else { continue }
          let entry = PlaylistItem(id: item.id, episode: episode(metadata), rank: rank)
          context.insert(entry)
          entry.playlist = playlist
        }
      }
    }

    mutating func importPlayback(
      _ snapshot: Legacy.PlaybackSnapshot, checkpoint: Legacy.Checkpoint?
    ) {
      let state = snapshot.state
      for metadata in (state.episodes ?? [:]).values { _ = episode(metadata) }
      for (id, history) in state.history ?? [:] {
        guard let episode = episodes[id] else { continue }
        let latest = history.latestProgress
        episode.progress =
          history.isPlayed ? 0 : latest?.position ?? max(0, history.position ?? 0)
        episode.measuredDuration = latest?.duration
        episode.playedAt = history.isPlayed ? history.playedAt ?? history.updatedAt : nil
        episode.isMarkedPlayed = history.isMarkedPlayed == true
        episode.lastListenedAt = history.updatedAt
        episode.isHiddenFromHistory = history.hiddenFromHistory == true
      }
      for (key, rate) in state.showRates ?? [:] { show(id: key)?.playbackRate = rate }
      for (key, gain) in state.showGains ?? [:] { show(id: key)?.gain = gain }
      for (id, var playback) in state.contexts ?? [:] {
        if id == state.active, let checkpoint, checkpoint.revision == snapshot.revision,
          checkpoint.context == id, checkpoint.occurrence == playback.current?.id
        {
          playback.position = checkpoint.position
          playback.updatedAt = checkpoint.date
        }
        let record = PlaybackContextRecord(context: id, state: playback)
        record.isActive = id == state.active
        context.insert(record)
      }
    }

    mutating func importDownloads(_ index: Legacy.DownloadIndex) {
      for record in index.records.values {
        let episode = episode(record.episode)
        let download = Download(episode: episode, isAutomatic: record.automatic == true)
        download.id = record.id
        download.sourceURL = record.episode.audioURL
        download.sourceDuration = record.episode.duration
        download.requestedAt = record.requestedAt
        download.file = record.file
        switch record.status {
        case .transferring:
          download.status = .transferring
        case .available:
          download.status = .available
        case .failed(let reason):
          download.status = .failed
          download.failureReason = reason
        }
        context.insert(download)
      }
      for id in index.skippedAutomaticDownloads ?? [] {
        episodes[id]?.skipsAutomaticDownload = true
      }
    }

    /// Brings in the cached episode lists of followed shows, so they can be browsed offline
    /// before their feeds load again.
    mutating func importCachedEpisodes(of showIDs: [String]) {
      for id in showIDs {
        guard let show = shows[id], let feed = cachedFeed(of: id) else { continue }
        show.update(from: feed.show)
        for metadata in feed.episodes { _ = episode(metadata) }
      }
    }

    func importAliases(_ aliases: [String: String]) {
      for (digest, showID) in aliases {
        context.insert(FeedAlias(digest: digest, showID: showID))
      }
    }

    /// Fills in shows for episodes saved from shows that were never followed, from their
    /// cached feeds or the feed addresses the earlier catalog recorded. When neither is left,
    /// the episode's audio address stands in until the show is opened from Search, which
    /// supplies the feed address.
    mutating func resolveMissingShows(feedAddresses: [String: URL]) {
      for (id, orphan) in orphans {
        guard let sample = orphan.episodes.first else { continue }
        let metadata =
          cachedFeed(of: id)?.show
          ?? PodcastShow(
            id: id, title: orphan.title, author: "", summary: "",
            feedURL: feedAddresses[id] ?? sample.audioURL, artworkURL: sample.artworkURL)
        let show = Show(metadata)
        context.insert(show)
        for episode in orphan.episodes { episode.show = show }
      }
    }

    private func cachedFeed(of id: String) -> PodcastFeed? {
      LegacyImport.decode(
        Legacy.CachedFeed.self, at: cachedFeeds.appending(path: PodcastURL.digest(id) + ".json"))?
        .feed
    }

    private mutating func show(id: String) -> Show? {
      if let show = shows[id] { return show }
      guard let metadata = showMetadata[id] else { return nil }
      let show = Show(metadata)
      context.insert(show)
      shows[id] = show
      return show
    }

    private mutating func episode(_ metadata: PodcastEpisode) -> Episode {
      if let existing = episodes[metadata.id] {
        if existing.summary.isEmpty, !metadata.summary.isEmpty {
          existing.summary = metadata.summary
        }
        return existing
      }
      let show = show(id: metadata.showID)
      let episode = Episode(metadata, show: show)
      context.insert(episode)
      episodes[metadata.id] = episode
      if show == nil {
        orphans[metadata.showID, default: (metadata.showTitle, [])].episodes.append(episode)
      }
      return episode
    }
  }
}

/// The file formats earlier versions wrote. Fields are optional so a partial file still
/// imports what it can.
private enum Legacy {
  struct Library: Decodable {
    let shows: [String: PodcastShow]?
    let followedShowIDs: [String]?
    let episodes: [String: PodcastEpisode]?
    let savedEpisodeIDs: [String]?
    let playlists: [Playlist]?
    let showOrders: [String: AppPreferences.ShowOrders]?
    let defaultShowOrders: EpisodeOrders?
    let defaultPlaylistOrders: EpisodeOrders?
    let downloadDefaults: DownloadDefaults?
    let followedAt: [String: Date]?
    let downloadSettings: [String: ShowSettings]?
  }

  struct Playlist: Decodable {
    struct Item: Decodable {
      let id: UUID
      let episodeID: String
    }

    let id: UUID
    let name: String
    let items: [Item]
    let orders: EpisodeOrders
  }

  struct ShowSettings: Decodable {
    let automatic: AutomaticDownloadRule?
    let removePlayed: Bool?
    let notifyAfter: Date?
  }

  struct PlaybackSnapshot: Decodable {
    let revision: UUID
    let state: PlaybackState
  }

  struct PlaybackState: Decodable {
    let active: PlaybackContextID?
    let contexts: [PlaybackContextID: ContextPlayback]?
    let episodes: [String: PodcastEpisode]?
    let history: [String: History]?
    let defaultGain: Double?
    let rate: Double?
    let showGains: [String: Double]?
    let showRates: [String: Double]?
  }

  struct History: Decodable {
    struct Progress: Decodable {
      let position: Double
      let duration: Double?
    }

    let updatedAt: Date
    let isPlayed: Bool
    let playedAt: Date?
    let isMarkedPlayed: Bool?
    let position: Double?
    let latestProgress: Progress?
    let hiddenFromHistory: Bool?
  }

  struct Checkpoint: Decodable {
    let revision: UUID
    let context: PlaybackContextID
    let occurrence: String
    let position: Double
    let date: Date
  }

  struct DownloadIndex: Decodable {
    struct Record: Decodable {
      enum Status: Decodable {
        case transferring
        case available
        case failed(String)
      }

      let id: UUID
      let episode: PodcastEpisode
      let requestedAt: Date
      let status: Status
      let automatic: Bool?
      let file: DownloadFile?
    }

    let records: [String: Record]
    let skippedAutomaticDownloads: Set<String>?
  }

  struct Identities: Decodable {
    let aliases: [String: String]
    /// Each show's feed address. Unlike the feed cache, the system doesn't purge this file.
    let locations: [String: URL]?
  }

  struct CatalogIndex: Decodable {
    let shows: [String: PodcastShow]
  }

  struct CachedFeed: Decodable {
    let feed: PodcastFeed
  }
}
