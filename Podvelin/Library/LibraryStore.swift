import Foundation
import Observation

@MainActor
@Observable
final class LibraryStore {
  private var state = State()
  private let fileURL: URL
  private let preferences: AppPreferences
  private(set) var loadError: LibraryError?
  private(set) var isLoaded = false
  @ObservationIgnored private let operations = StoreOperations()

  init(directory: URL, preferences: AppPreferences) {
    fileURL = directory.appending(path: "Library.json", directoryHint: .notDirectory)
    self.preferences = preferences
  }

  func restore() async {
    guard !isLoaded else { return }
    _ = await operations.enqueue { await self.loadIfNeeded() }.result
  }

  var followedShows: [PodcastShow] { state.followedShowIDs.compactMap { state.shows[$0] } }
  var savedEpisodes: [PodcastEpisode] { state.savedEpisodeIDs.compactMap { state.episodes[$0] } }
  var playlists: [PodcastPlaylist] { state.playlists }
  var downloadDefaults: DownloadDefaults { preferences.values.downloads }

  func episode(id: PodcastEpisode.ID) -> PodcastEpisode? { state.episodes[id] }
  var trackedEpisodeIDs: Set<PodcastEpisode.ID> { Set(state.episodes.keys) }
  func episodeReferences(for showID: PodcastShow.ID) -> [PodcastEpisode] {
    state.episodes.values.filter { $0.showID == showID }
  }
  func playlist(id: PodcastPlaylist.ID) -> PodcastPlaylist? {
    state.playlists.first { $0.id == id }
  }

  func isFollowing(_ show: PodcastShow) -> Bool { isFollowing(id: show.id) }
  func isFollowing(id: PodcastShow.ID) -> Bool { state.shows[id] != nil }
  func isSaved(_ episode: PodcastEpisode) -> Bool { state.savedEpisodeIDs.contains(episode.id) }

  func toggleFollow(_ show: PodcastShow) async throws {
    try await commit { next in
      if let index = next.followedShowIDs.firstIndex(of: show.id) {
        next.followedShowIDs.remove(at: index)
        next.shows.removeValue(forKey: show.id)
        next.followedAt?.removeValue(forKey: show.id)
      } else {
        next.shows[show.id] = show
        next.followedShowIDs.insert(show.id, at: 0)
        let date = Date.now
        next.followedAt = next.followedAt ?? [:]
        next.followedAt?[show.id] = date
        if next.downloadSettings?[show.id]?.notifyAfter != nil {
          next.downloadSettings?[show.id]?.notifyAfter = date
        }
      }
    }
  }

  func toggleSave(_ episode: PodcastEpisode) async throws {
    try await commit { next in
      if let index = next.savedEpisodeIDs.firstIndex(of: episode.id) {
        next.savedEpisodeIDs.remove(at: index)
        next.pruneUnreferencedEpisodes()
      } else {
        next.episodes[episode.id] = next.episodes[episode.id] ?? episode
        next.savedEpisodeIDs.insert(episode.id, at: 0)
      }
    }
  }

  func orders(for show: PodcastShow) -> EpisodeOrders {
    let defaults = preferences.values.showOrders.resolved(for: show)
    return state.showOrders[show.id]?.resolved(over: defaults) ?? defaults
  }

  func hasCustomOrders(for show: PodcastShow) -> Bool { state.showOrders[show.id] != nil }
  func hasCustomPlaybackOrder(for show: PodcastShow) -> Bool {
    state.showOrders[show.id]?.playback != nil
  }

  func downloadSettings(for id: PodcastShow.ID) -> ShowDownloadSettings {
    state.downloadSettings?[id] ?? ShowDownloadSettings()
  }

  func feedPreferences(for id: PodcastShow.ID) -> ShowFeedPreferences {
    guard isFollowing(id: id) else { return ShowFeedPreferences(downloads: .off, notifyAfter: nil) }
    let settings = downloadSettings(for: id)
    var downloads = settings.automatic ?? downloadDefaults.automatic
    if downloads.policy == .allNew, let followed = state.followedAt?[id],
      followed > downloads.enabledAt
    {
      downloads = AutomaticDownloadRule(policy: .allNew, enabledAt: followed)
    }
    return ShowFeedPreferences(downloads: downloads, notifyAfter: settings.notifyAfter)
  }

  func removesPlayedDownloads(for id: PodcastShow.ID) -> Bool {
    downloadSettings(for: id).removePlayed ?? downloadDefaults.removePlayed
  }

  func entries(in playlist: PodcastPlaylist, order: EpisodeOrder) -> [PlaylistEntry] {
    order.arrange(
      playlist.items.compactMap { item in
        state.episodes[item.episodeID].map { PlaylistEntry(item: item, episode: $0) }
      }
    )
  }

  @discardableResult
  func createPlaylist(named name: String, containing episode: PodcastEpisode? = nil) async throws
    -> PodcastPlaylist
  {
    let items = episode.map { [PlaylistItem(id: UUID(), episodeID: $0.id)] } ?? []
    let name = try Self.validatedName(name)
    await restore()
    let orders = preferences.values.playlistOrders
    return try await commit { next in
      let playlist = PodcastPlaylist(id: UUID(), name: name, items: items, orders: orders)
      if let episode { next.episodes[episode.id] = next.episodes[episode.id] ?? episode }
      next.playlists.append(playlist)
      return playlist
    }
  }

  func renamePlaylist(_ id: PodcastPlaylist.ID, to name: String) async throws {
    let name = try Self.validatedName(name)
    try await editPlaylist(id) { $0.name = name }
  }

  func deletePlaylist(_ id: PodcastPlaylist.ID) async throws {
    try await commit { next in
      guard let index = next.playlists.firstIndex(where: { $0.id == id }) else { return }
      next.playlists.remove(at: index)
      next.pruneUnreferencedEpisodes()
    }
  }

  @discardableResult
  func addEpisode(_ episode: PodcastEpisode, to id: PodcastPlaylist.ID) async throws -> PlaylistItem
  {
    let item = PlaylistItem(id: UUID(), episodeID: episode.id)
    try await commit { next in
      let index = try next.playlistIndex(id)
      next.episodes[episode.id] = next.episodes[episode.id] ?? episode
      next.playlists[index].items.append(item)
    }
    return item
  }

  func removeItems(_ ids: Set<PlaylistItem.ID>, from playlistID: PodcastPlaylist.ID) async throws {
    try await commit { next in
      let index = try next.playlistIndex(playlistID)
      guard next.playlists[index].items.contains(where: { ids.contains($0.id) }) else { return }
      next.playlists[index].items.removeAll { ids.contains($0.id) }
      next.pruneUnreferencedEpisodes()
    }
  }

  func moveItems(
    in id: PodcastPlaylist.ID, fromOffsets offsets: IndexSet, toOffset destination: Int,
    expectedItems: [PlaylistItem]
  ) async throws {
    guard !offsets.isEmpty else { return }
    try await editPlaylist(id) { playlist in
      guard playlist.orders.display == .manual else { throw LibraryError.manualDisplayRequired }
      guard playlist.items == expectedItems, let last = offsets.last, last < playlist.items.count,
        (0...playlist.items.count).contains(destination)
      else { throw LibraryError.invalidMove }

      let moving = offsets.map { playlist.items[$0] }
      let insertionIndex = destination - offsets.count(in: 0..<destination)
      playlist.items = playlist.items.enumerated().compactMap { index, item in
        offsets.contains(index) ? nil : item
      }
      playlist.items.insert(contentsOf: moving, at: insertionIndex)
    }
  }

  func setOrder(_ order: EpisodeOrder, field: EpisodeOrderField, for show: PodcastShow)
    async throws
  {
    guard order != .manual else { throw LibraryError.invalidShowOrder }
    try await commit { next in
      switch field {
      case .display: next.showOrders[show.id, default: .init()].display = order
      case .playback: next.showOrders[show.id, default: .init()].playback = order
      }
    }
  }

  func clearOrders(for show: PodcastShow) async throws {
    _ = try await commit { $0.showOrders.removeValue(forKey: show.id) }
  }

  func setAutomaticDownloadPolicy(_ policy: AutomaticDownloadPolicy?, for id: PodcastShow.ID)
    async throws
  {
    try await commit { next in
      next.editDownloadSettings(for: id) { settings in
        guard settings.automatic?.policy != policy else { return }
        settings.automatic = policy.map { AutomaticDownloadRule(policy: $0, enabledAt: .now) }
      }
    }
  }

  func setRemovePlayedDownloads(_ enabled: Bool?, for id: PodcastShow.ID) async throws {
    try await commit { $0.editDownloadSettings(for: id) { $0.removePlayed = enabled } }
  }

  func setEpisodeNotifications(_ enabled: Bool, for id: PodcastShow.ID) async throws {
    try await commit { next in
      guard !enabled || next.shows[id] != nil else { return }
      next.editDownloadSettings(for: id) { settings in
        settings.notifyAfter = enabled ? settings.notifyAfter ?? .now : nil
      }
    }
  }

  func advanceNotifications(for id: PodcastShow.ID, from before: Date, through date: Date)
    async throws -> Bool
  {
    try await commit { next in
      guard next.shows[id] != nil, next.downloadSettings?[id]?.notifyAfter == before else {
        return false
      }
      next.downloadSettings?[id]?.notifyAfter = date
      return true
    }
  }

  func setOrder(_ order: EpisodeOrder, field: EpisodeOrderField, forPlaylist id: PodcastPlaylist.ID)
    async throws
  {
    try await editPlaylist(id) { $0.orders[keyPath: field.keyPath] = order }
  }

  func remember(_ feeds: [PodcastFeed]) async throws {
    guard !feeds.isEmpty else { return }
    try await commit { next in
      for feed in feeds {
        let show = feed.show
        if let previous = next.shows[show.id], previous != show { next.shows[show.id] = show }
        for episode in feed.episodes {
          if let previous = next.episodes[episode.id], previous != episode {
            next.episodes[episode.id] = episode
          }
        }
      }
    }
  }

  private func editPlaylist(
    _ id: PodcastPlaylist.ID, _ edit: @escaping @Sendable (inout PodcastPlaylist) throws -> Void
  ) async throws {
    try await commit { next in
      let index = try next.playlistIndex(id)
      try edit(&next.playlists[index])
    }
  }

  private func commit<Value: Sendable>(_ edit: @escaping @Sendable (inout State) throws -> Value)
    async throws -> Value
  {
    try await operations.enqueue {
      await self.loadIfNeeded()
      if let loadError = self.loadError { throw loadError }
      let previous = self.state
      let (next, value) = try await Self.editAndSave(previous, at: self.fileURL, edit: edit)
      if let next { self.state = next }
      return value
    }.value
  }

  private func loadIfNeeded() async {
    guard !isLoaded else { return }
    do {
      state = try await Self.load(from: fileURL)
      preferences.migrateLibrary(
        downloads: state.downloadDefaults, showOrders: state.defaultShowOrders,
        playlistOrders: state.defaultPlaylistOrders)
    } catch {
      loadError = .unreadableLibrary
    }
    isLoaded = true
  }

  @concurrent
  private nonisolated static func load(from url: URL) async throws -> State {
    do {
      let data = try Data(contentsOf: url)
      let state = try JSONDecoder().decode(State.self, from: data)
      guard state.version == State.currentVersion else { throw LibraryError.unreadableLibrary }
      return state
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return State()
    }
  }

  @concurrent
  private nonisolated static func editAndSave<Value: Sendable>(
    _ previous: State, at url: URL, edit: @Sendable (inout State) throws -> Value
  ) async throws -> (State?, Value) {
    var next = previous
    let value = try edit(&next)
    guard next != previous else { return (nil, value) }
    do {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try JSONEncoder().encode(next).write(to: url, options: .atomic)
    } catch {
      throw LibraryError.couldNotSave
    }
    return (next, value)
  }

  private static func validatedName(_ name: String) throws -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw LibraryError.emptyPlaylistName }
    return trimmed
  }

  private struct State: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version = currentVersion
    var shows: [PodcastShow.ID: PodcastShow] = [:]
    var followedShowIDs: [PodcastShow.ID] = []
    var episodes: [PodcastEpisode.ID: PodcastEpisode] = [:]
    var savedEpisodeIDs: [PodcastEpisode.ID] = []
    var playlists: [PodcastPlaylist] = []
    var showOrders: [PodcastShow.ID: AppPreferences.ShowOrders] = [:]
    // Legacy defaults are retained for version 1 archives and imported once.
    var defaultShowOrders: EpisodeOrders?
    var defaultPlaylistOrders = EpisodeOrders.manual
    var downloadDefaults: DownloadDefaults?
    var followedAt: [PodcastShow.ID: Date]?
    var downloadSettings: [PodcastShow.ID: ShowDownloadSettings]?

    mutating func editDownloadSettings(
      for id: PodcastShow.ID, _ edit: (inout ShowDownloadSettings) -> Void
    ) {
      var settings = downloadSettings?[id] ?? ShowDownloadSettings()
      edit(&settings)
      if settings == ShowDownloadSettings() {
        downloadSettings?.removeValue(forKey: id)
      } else {
        downloadSettings = downloadSettings ?? [:]
        downloadSettings?[id] = settings
      }
    }

    func playlistIndex(_ id: PodcastPlaylist.ID) throws -> Int {
      guard let index = playlists.firstIndex(where: { $0.id == id }) else {
        throw LibraryError.playlistMissing
      }
      return index
    }

    mutating func pruneUnreferencedEpisodes() {
      var remaining = Set(savedEpisodeIDs)
      for playlist in playlists { remaining.formUnion(playlist.items.map(\.episodeID)) }
      episodes = episodes.filter { remaining.contains($0.key) }
    }
  }
}

enum LibraryError: LocalizedError {
  case unreadableLibrary
  case couldNotSave
  case playlistMissing
  case emptyPlaylistName
  case invalidMove
  case manualDisplayRequired
  case invalidShowOrder

  var errorDescription: String? {
    switch self {
    case .unreadableLibrary:
      "The saved library couldn’t be opened. Its data is still on this device."
    case .couldNotSave: "The library change couldn’t be saved. Try again."
    case .playlistMissing: "This playlist is no longer in your library."
    case .emptyPlaylistName: "Enter a name for the playlist."
    case .invalidMove: "The playlist changed while you were editing it. Try moving the item again."
    case .manualDisplayRequired: "Choose Manual display order before moving items."
    case .invalidShowOrder: "Choose a date order for podcast shows."
    }
  }
}
