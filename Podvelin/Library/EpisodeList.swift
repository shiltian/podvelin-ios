import Foundation
import Observation
import SwiftData

/// Episodes found off the main thread, and again when a save changes shows, episodes, or
/// downloads. What shows them is redrawn only when others are found, and reads each episode's
/// record as it shows it, so a long list costs no more than what's on screen.
@MainActor
@Observable
final class EpisodeList {
  typealias Search = @Sendable (ModelContext) throws -> [PersistentIdentifier]

  /// The episodes found, or nil until they are.
  private(set) var identifiers: [PersistentIdentifier]?
  @ObservationIgnored private let context: ModelContext
  @ObservationIgnored private let background: BackgroundCatalog
  @ObservationIgnored private var search: Search
  @ObservationIgnored private var searches = 0
  /// The records read so far.
  @ObservationIgnored private var records: [PersistentIdentifier: Episode] = [:]
  @ObservationIgnored private var changes: StoreChanges?
  @ObservationIgnored private var updates: Task<Void, Never>?

  init(context: ModelContext, search: @escaping Search = { _ in [] }) {
    self.context = context
    self.search = search
    background = BackgroundCatalog(modelContainer: context.container)
    let (saves, saved) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    changes = StoreChanges(
      of: [Show.self, Episode.self, Download.self], in: context.container
    ) { [weak self] deleted in
      // A removed record can't be drawn again, so it leaves as the main context removes it.
      if !deleted.isEmpty, Thread.isMainThread {
        MainActor.assumeIsolated { self?.leaveOut(deleted) }
      }
      saved.yield()
    }
    updates = Task { [weak self] in
      for await _ in saves {
        guard !Task.isCancelled else { return }
        await self?.update()
      }
    }
  }

  isolated deinit {
    updates?.cancel()
  }

  /// Finds other episodes from now on.
  func find(_ search: @escaping Search) async {
    self.search = search
    searches += 1
    await update()
  }

  /// Finds the episodes with these identifiers, each once, in their order.
  func find(ids: [String]) async {
    await find { context in
      let found = try context.fetch(Episode.withIDs(ids)).map { ($0.id, $0.persistentModelID) }
      var records = Dictionary(found, uniquingKeysWith: { first, _ in first })
      return ids.compactMap { records.removeValue(forKey: $0) }
    }
  }

  /// Finds the episodes before returning, for what shows at launch.
  func findNow() {
    if let found = try? search(context) { show(found) }
  }

  func update() async {
    guard searches > 0 || identifiers != nil else { return }
    let current = searches
    guard let found = try? await background.read(search), current == searches else { return }
    show(found)
  }

  /// The first episodes, their records read together.
  func episodes(limit: Int? = nil) -> [Episode] {
    let shown = Array((identifiers ?? []).prefix(limit ?? .max))
    let unread = shown.filter { records[$0] == nil }
    if !unread.isEmpty {
      let descriptor = FetchDescriptor<Episode>(
        predicate: #Predicate { unread.contains($0.persistentModelID) })
      for episode in (try? context.fetch(descriptor)) ?? [] {
        records[episode.persistentModelID] = episode
      }
    }
    return shown.compactMap { records[$0] }
  }

  /// An episode's record, unless it was removed.
  func episode(_ id: PersistentIdentifier) -> Episode? {
    if let episode = records[id] { return episode }
    var descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.persistentModelID == id })
    descriptor.fetchLimit = 1
    let episode = context.first(descriptor)
    records[id] = episode
    return episode
  }

  private func show(_ found: [PersistentIdentifier]) {
    guard found != identifiers else { return }
    identifiers = found
    let kept = Set(found)
    records = records.filter { kept.contains($0.key) }
  }

  private func leaveOut(_ deleted: Set<PersistentIdentifier>) {
    for id in deleted { records[id] = nil }
    if identifiers?.contains(where: deleted.contains) == true {
      identifiers?.removeAll(where: deleted.contains)
    }
  }
}

extension EpisodeList {
  /// Your listening history, the episodes you listened to most recently first.
  nonisolated static func history(in context: ModelContext) throws -> [PersistentIdentifier] {
    var history = LibraryQuery.history
    // Identifiers can't be sorted with changes that aren't saved.
    history.includePendingChanges = false
    return try context.fetchIdentifiers(history)
  }

  /// Home's New Episodes: each followed show's latest episode, released in the last 30 days,
  /// until you play or start it, newest first. An episode you've started is in Continue Playing
  /// instead, and a show whose latest episode you've played has none here, even with older ones
  /// unplayed.
  nonisolated static func newEpisodes(
    in context: ModelContext, now: Date = .now
  ) throws -> [PersistentIdentifier] {
    let cutoff = now.addingTimeInterval(-30 * 86_400)
    let followed = FetchDescriptor<Show>(predicate: #Predicate { $0.followedAt != nil })
    // Each show's latest is read through the show's index. Reading every show's episodes of
    // those 30 days takes ten times as long.
    let latest = try context.fetch(followed).compactMap { show in
      var releases = Episode.releases(of: show.id, after: cutoff, through: now)
      releases.fetchLimit = 1
      return try context.fetch(releases).first
    }
    return latest.filter { $0.playedAt == nil && $0.progress == 0 }
      .sorted { ($0.publishedAt ?? .distantPast, $0.id) > ($1.publishedAt ?? .distantPast, $1.id) }
      .map(\.persistentModelID)
  }

  /// The followed shows' episodes released in the last 30 days, newest first.
  nonisolated static func latest(
    in context: ModelContext, limit: Int, now: Date = .now
  ) throws -> [PersistentIdentifier] {
    let cutoff = now.addingTimeInterval(-30 * 86_400)
    let followed = FetchDescriptor<Show>(predicate: #Predicate { $0.followedAt != nil })
    // Read show by show, through the show's index, as New Episodes are.
    let releases = try context.fetch(followed).flatMap { show in
      var releases = Episode.releases(of: show.id, after: cutoff, through: now)
      releases.fetchLimit = limit
      releases.propertiesToFetch = [\.id, \.publishedAt]
      return try context.fetch(releases)
    }
    return releases
      .sorted { ($0.publishedAt ?? .distantPast, $0.id) > ($1.publishedAt ?? .distantPast, $1.id) }
      .prefix(limit).map(\.persistentModelID)
  }
}
