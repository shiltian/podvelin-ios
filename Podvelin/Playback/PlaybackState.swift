import Foundation

enum PlaybackContextID: Codable, Hashable, Sendable {
  case episode(String)
  case show(String)
  case playlist(UUID)
}

struct PlaybackEntry: Identifiable, Hashable, Sendable {
  let id: String
  let episode: PodcastEpisode

  init(episode: PodcastEpisode, id: String? = nil) {
    self.id = id ?? episode.id
    self.episode = episode
  }

  fileprivate var reference: PlaybackReference {
    PlaybackReference(id: id, episodeID: episode.id)
  }
}

/// One appearance of an episode in a show, playlist, or standalone context. A playlist can
/// contain the same episode more than once, so the entry identifier tells them apart.
struct PlaybackOccurrence: Hashable, Sendable {
  let context: PlaybackContextID
  let entryID: String
}

struct PlaybackResumePoint: Identifiable, Hashable, Sendable {
  let context: PlaybackContextID
  let entry: PlaybackEntry
  let position: Double
  let updatedAt: Date

  var id: PlaybackContextID { context }
  var occurrence: PlaybackOccurrence { PlaybackOccurrence(context: context, entryID: entry.id) }
}

struct PlaybackContinuation: Identifiable, Equatable, Sendable {
  enum ID: Hashable {
    case context(PlaybackContextID)
    case episode(PodcastEpisode.ID)
  }

  let entry: PlaybackEntry
  let position: Double
  let updatedAt: Date
  let context: PlaybackContextID?

  var episode: PodcastEpisode { entry.episode }
  var occurrence: PlaybackOccurrence? {
    context.map { PlaybackOccurrence(context: $0, entryID: entry.id) }
  }
  var id: ID {
    if let context, context != .episode(episode.id) { return .context(context) }
    return .episode(episode.id)
  }
}

struct PlaybackQueueItem: Identifiable, Hashable, Sendable {
  let entry: PlaybackEntry
  let isManual: Bool

  var id: String { entry.id }
}

struct PlaybackHistoryEntry: Identifiable, Hashable, Sendable {
  let episode: PodcastEpisode
  let updatedAt: Date
  let isPlayed: Bool
  let position: Double

  var id: String { episode.id }
}

struct PlaybackReference: Codable, Hashable, Sendable {
  let id: String
  let episodeID: String
}

struct ContextPlayback: Codable, Equatable, Sendable {
  var current: PlaybackReference?
  var anchor: PlaybackReference
  var position: Double
  var updatedAt: Date
  var inserted: [PlaybackReference] = []
  var upcoming: [PlaybackReference]
  var omitted: Set<String> = []
}

struct EpisodePlaybackProgress: Codable, Sendable {
  var position: Double
  var duration: Double?
}

struct EpisodeHistory: Codable, Sendable {
  var updatedAt: Date
  var isPlayed = false
  var playedAt: Date?
  var isMarkedPlayed: Bool?
  // Standalone playback retains its own resume position.
  var position: Double = 0
  var latestProgress: EpisodePlaybackProgress?
  var hiddenFromHistory: Bool?

  var savedProgress: EpisodePlaybackProgress? {
    if let latestProgress { return latestProgress }
    guard !isPlayed, position.isFinite, position > 0 else { return nil }
    return EpisodePlaybackProgress(position: position)
  }
}

struct PlaybackState: Codable, Sendable {
  var active: PlaybackContextID?
  private(set) var contexts: [PlaybackContextID: ContextPlayback] = [:]
  private(set) var episodes: [String: PodcastEpisode] = [:]
  private(set) var history: [String: EpisodeHistory] = [:]
  // Legacy defaults are retained for version 1 archives and imported once.
  var defaultGain: Double = 0
  var rate: Double = 1
  var showGains: [String: Double] = [:]
  var showRates: [String: Double]?

  var current: ContextPlayback? { active.flatMap { contexts[$0] } }

  mutating func start(
    _ context: PlaybackContextID,
    entries: [PlaybackEntry],
    startingAt id: String,
    position: Double = 0,
    now: Date = .now
  ) -> Bool {
    guard let index = entries.firstIndex(where: { $0.id == id }) else { return false }
    let chosen = entries[index]
    remember(chosen.episode)
    remember(entries)
    let entry = chosen.reference
    contexts[context] = ContextPlayback(
      current: entry,
      anchor: entry,
      position: position,
      updatedAt: now,
      inserted: contexts[context]?.inserted ?? [],
      upcoming: entries.dropFirst(index + 1).map(\.reference)
    )
    active = context
    return true
  }

  mutating func resume(_ context: PlaybackContextID, now: Date = .now) -> Bool {
    guard contexts[context]?.current != nil else { return false }
    contexts[context]?.updatedAt = now
    active = context
    return true
  }

  mutating func updateContinuation(for context: PlaybackContextID, entries: [PlaybackEntry]) -> Bool
  {
    guard let progress = contexts[context] else { return false }
    let anchorIndex = entries.firstIndex { $0.id == progress.anchor.id }
    let suffix: ArraySlice<PlaybackEntry>
    if let anchorIndex {
      suffix = entries.dropFirst(anchorIndex + 1)
    } else {
      // A removed playing occurrence remains detached. Resume continuation from
      // the earliest surviving item that had been in its upcoming sequence.
      let upcomingIDs = Set(progress.upcoming.map(\.id))
      suffix = entries.drop(while: { !upcomingIDs.contains($0.id) })
    }
    let upcoming = suffix.map(\.reference).filter { !progress.omitted.contains($0.id) }
    remember(suffix)
    guard upcoming != progress.upcoming else { return false }
    contexts[context]?.upcoming = upcoming
    return true
  }

  mutating func enqueue(_ episode: PodcastEpisode, first: Bool) -> Bool {
    guard let active, contexts[active]?.current != nil else { return false }
    remember(episode)
    let entry = PlaybackReference(id: UUID().uuidString, episodeID: episode.id)
    if first {
      contexts[active]?.inserted.insert(entry, at: 0)
    } else {
      contexts[active]?.inserted.append(entry)
    }
    return true
  }

  mutating func removeQueueItem(_ id: String) -> Bool {
    guard let active, let progress = contexts[active] else { return false }
    if let index = progress.inserted.firstIndex(where: { $0.id == id }) {
      contexts[active]?.inserted.remove(at: index)
      return true
    }
    if let index = progress.upcoming.firstIndex(where: { $0.id == id }) {
      contexts[active]?.upcoming.remove(at: index)
      contexts[active]?.omitted.insert(id)
      return true
    }
    return false
  }

  mutating func moveQueueItems(fromOffsets offsets: IndexSet, toOffset destination: Int) -> Bool {
    guard let active, let inserted = contexts[active]?.inserted, !offsets.isEmpty,
      let last = offsets.last, last < inserted.count, (0...inserted.count).contains(destination)
    else { return false }
    let moved = offsets.map { inserted[$0] }
    let target = destination - offsets.count(in: 0..<destination)
    var reordered = inserted.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
    reordered.insert(contentsOf: moved, at: target)
    guard reordered != inserted else { return false }
    contexts[active]?.inserted = reordered
    return true
  }

  mutating func advance(to id: String? = nil, completed: Bool = false, now: Date = .now) -> Bool {
    guard let active, var progress = contexts[active], let previous = progress.current else {
      return false
    }
    if let index = progress.inserted.firstIndex(where: { id == nil || id == $0.id }) {
      progress.current = progress.inserted.remove(at: index)
    } else if let index = progress.upcoming.firstIndex(where: { id == nil || id == $0.id }) {
      let next = progress.upcoming[index]
      progress.current = next
      progress.anchor = next
      progress.upcoming.removeFirst(index + 1)
    } else if id == nil {
      progress.current = nil
    } else {
      return false
    }
    if completed {
      var entry = history[previous.episodeID] ?? EpisodeHistory(updatedAt: now)
      entry.isPlayed = true
      entry.playedAt = now
      entry.updatedAt = now
      if active == .episode(previous.episodeID) { entry.position = 0 }
      entry.latestProgress = EpisodePlaybackProgress(
        position: 0, duration: entry.latestProgress?.duration)
      history[previous.episodeID] = entry
    }
    progress.position = 0
    progress.updatedAt = now
    contexts[active] = progress
    return true
  }

  mutating func checkpoint(
    _ position: Double, duration: Double? = nil, at date: Date = .now
  ) -> Bool {
    guard position.isFinite, position >= 0, let active, let current = contexts[active]?.current
    else {
      return false
    }
    contexts[active]?.position = position
    contexts[active]?.updatedAt = date
    var episodeHistory = history[current.episodeID] ?? EpisodeHistory(updatedAt: date)
    episodeHistory.updatedAt = date
    if active == .episode(current.episodeID) { episodeHistory.position = position }
    episodeHistory.latestProgress = EpisodePlaybackProgress(
      position: position, duration: duration ?? episodeHistory.latestProgress?.duration)
    history[current.episodeID] = episodeHistory
    return true
  }

  mutating func recoverEpisodeProgress() {
    var checkpoints = [String: ContextPlayback]()
    for context in contexts.values {
      guard let id = context.current?.episodeID, context.position.isFinite, context.position > 0,
        history[id]?.latestProgress == nil, history[id]?.isPlayed != true
      else { continue }
      if let existing = checkpoints[id], existing.updatedAt >= context.updatedAt { continue }
      checkpoints[id] = context
    }
    for (id, context) in checkpoints {
      var entry = history[id] ?? EpisodeHistory(updatedAt: context.updatedAt)
      entry.latestProgress = EpisodePlaybackProgress(position: context.position)
      history[id] = entry
    }
  }

  mutating func setPlayed(
    _ played: Bool, for episode: PodcastEpisode, addToHistory: Bool = true, now: Date = .now
  ) {
    if addToHistory {
      remember(episode)
    } else if episodes[episode.id] == nil {
      episodes[episode.id] = archivedMetadata(episode)
    }
    var entry = history[episode.id] ?? EpisodeHistory(updatedAt: now)
    if history[episode.id] == nil, !addToHistory { entry.hiddenFromHistory = true }
    entry.isPlayed = played
    entry.playedAt = played ? entry.playedAt ?? now : nil
    entry.isMarkedPlayed = played ? true : nil
    entry.updatedAt = now
    if played {
      entry.latestProgress = EpisodePlaybackProgress(
        position: 0, duration: entry.latestProgress?.duration)
    }
    history[episode.id] = entry
  }

  mutating func setHistoryHidden(_ hidden: Bool, for id: PodcastEpisode.ID) -> Bool {
    guard var entry = history[id], (entry.hiddenFromHistory == true) != hidden else { return false }
    entry.hiddenFromHistory = hidden ? true : nil
    if !hidden { entry.updatedAt = .now }
    history[id] = entry
    return true
  }

  mutating func removeContext(_ context: PlaybackContextID) {
    contexts.removeValue(forKey: context)
    if active == context { active = nil }
  }

  mutating func compact() {
    var referenced = Set(history.keys)
    for progress in contexts.values {
      if let current = progress.current { referenced.insert(current.episodeID) }
      referenced.insert(progress.anchor.episodeID)
      for item in progress.upcoming { referenced.insert(item.episodeID) }
      for item in progress.inserted { referenced.insert(item.episodeID) }
    }
    episodes = episodes.filter { referenced.contains($0.key) }
  }

  mutating func remember(_ episode: PodcastEpisode) {
    if episodes[episode.id] == nil || episodes[episode.id] == archivedMetadata(episode) {
      episodes[episode.id] = episode
    }
  }

  mutating func refreshMetadata(from updated: some Sequence<PodcastEpisode>) -> Bool {
    var changed = false
    for episode in updated {
      guard let previous = episodes[episode.id] else { continue }
      let next = previous.summary.isEmpty ? archivedMetadata(episode) : episode
      guard previous != next else { continue }
      episodes[episode.id] = next
      changed = true
    }
    return changed
  }

  private mutating func remember(_ entries: some Sequence<PlaybackEntry>) {
    for entry in entries where episodes[entry.episode.id] == nil {
      episodes[entry.episode.id] = archivedMetadata(entry.episode)
    }
  }

  private func archivedMetadata(_ episode: PodcastEpisode) -> PodcastEpisode {
    // The feed cache keeps full notes. Archived queue entries keep playable metadata.
    PodcastEpisode(
      id: episode.id, showID: episode.showID, showTitle: episode.showTitle, title: episode.title,
      summary: "", audioURL: episode.audioURL, artworkURL: episode.artworkURL,
      publishedAt: episode.publishedAt, duration: episode.duration,
      transcriptSources: episode.transcriptSources, websiteURL: episode.websiteURL,
      isVideo: episode.isVideo, audioMediaType: episode.audioMediaType,
      publisherIdentity: episode.publisherIdentity
    )
  }
}
