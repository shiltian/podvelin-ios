import Foundation

/// A place episodes are played from. Each keeps its own position and continuation.
enum PlaybackContextID: Codable, Hashable, Sendable {
  case episode(String)
  case show(String)
  case playlist(UUID)

  /// A stable string form used as the stored record's unique key.
  var key: String {
    switch self {
    case .episode(let id): "episode:" + id
    case .show(let id): "show:" + id
    case .playlist(let id): "playlist:" + id.uuidString
    }
  }

  init?(key: String) {
    guard let separator = key.firstIndex(of: ":") else { return nil }
    let value = String(key[key.index(after: separator)...])
    switch key[..<separator] {
    case "episode": self = .episode(value)
    case "show": self = .show(value)
    case "playlist":
      guard let id = UUID(uuidString: value) else { return nil }
      self = .playlist(id)
    default: return nil
    }
  }
}

/// One appearance of an episode in a show, playlist, or standalone context. A playlist can
/// contain the same episode more than once, so the entry identifier tells them apart.
struct PlaybackOccurrence: Hashable, Sendable {
  let context: PlaybackContextID
  let entryID: String
}

/// An episode at a position in a context's sequence.
struct PlaybackEntry: Identifiable, Hashable {
  let id: String
  let episode: Episode

  init(episode: Episode, id: String? = nil) {
    self.id = id ?? episode.id
    self.episode = episode
  }

  var reference: PlaybackReference { PlaybackReference(id: id, episodeID: episode.id) }
}

/// What a play control stands for. Every control and CarPlay row asks the player whether
/// its target is loaded, shows where it is, and plays it the same way.
enum PlaybackTarget: Hashable {
  /// An episode on its own, as in Home, Saved, or Search.
  case episode(Episode)
  /// One occurrence of an episode in a show's or playlist's list.
  case occurrence(Episode, PlaybackOccurrence)
  /// A Continue Playing item.
  case continuation(PlaybackContinuation)
  /// An item in Up Next.
  case queued(PlaybackQueueItem)
  /// A show's or playlist's place, for its Play or Resume control.
  case place(PlaybackContextID)
}

struct PlaybackResumePoint: Identifiable, Hashable {
  let context: PlaybackContextID
  let entry: PlaybackEntry
  var position: Double
  let updatedAt: Date

  var id: PlaybackContextID { context }
}

/// An unfinished episode for Continue Playing, with the context that resumes it.
struct PlaybackContinuation: Identifiable, Hashable {
  enum ID: Hashable {
    case context(PlaybackContextID)
    case episode(String)
  }

  let entry: PlaybackEntry
  let position: Double
  let updatedAt: Date
  let context: PlaybackContextID?

  var episode: Episode { entry.episode }
  var occurrence: PlaybackOccurrence? {
    context.map { PlaybackOccurrence(context: $0, entryID: entry.id) }
  }
  var id: ID {
    if let context, context != .episode(episode.id) { return .context(context) }
    return .episode(episode.id)
  }
}

struct PlaybackQueueItem: Identifiable, Hashable {
  let entry: PlaybackEntry
  let isManual: Bool

  var id: String { entry.id }
}

struct PlaybackReference: Codable, Hashable, Sendable {
  let id: String
  let episodeID: String
}

/// A position a context recorded while playing one of its occurrences.
struct PlaybackCheckpoint: Codable, Equatable, Sendable {
  let entryID: String
  let position: Double
  let recordedAt: Date
}

/// The stored state of one context: the current occurrence and position, Play Next items,
/// and the continuation built from the context's playback order.
struct ContextPlayback: Codable, Equatable, Sendable {
  var current: PlaybackReference?
  /// The last occurrence taken from the continuation. Order changes rebuild the
  /// continuation from here.
  var anchor: PlaybackReference
  var position: Double
  var updatedAt: Date
  var inserted: [PlaybackReference] = []
  var upcoming: [PlaybackReference]
  /// Continuation items the user removed. They stay out when the order is rebuilt.
  var omitted: Set<String> = []

  init(
    current: PlaybackReference?, anchor: PlaybackReference, position: Double, updatedAt: Date,
    inserted: [PlaybackReference] = [], upcoming: [PlaybackReference]
  ) {
    self.current = current
    self.anchor = anchor
    self.position = position
    self.updatedAt = updatedAt
    self.inserted = inserted
    self.upcoming = upcoming
  }

  /// Starts at `id` in `entries`. Play Next items already in the context are kept.
  init?(
    entries: [PlaybackReference], startingAt id: String, position: Double, now: Date,
    keeping inserted: [PlaybackReference] = []
  ) {
    guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
    let entry = entries[index]
    self.init(
      current: entry, anchor: entry, position: position, updatedAt: now, inserted: inserted,
      upcoming: Array(entries.dropFirst(index + 1)))
  }

  /// Rebuilds the continuation after the anchor from a new order or membership.
  mutating func updateContinuation(_ entries: [PlaybackReference]) -> Bool {
    let suffix: ArraySlice<PlaybackReference>
    if let anchorIndex = entries.firstIndex(where: { $0.id == anchor.id }) {
      suffix = entries.dropFirst(anchorIndex + 1)
    } else {
      // A removed playing occurrence remains detached. Continue from the earliest
      // surviving item that had been in its upcoming sequence.
      let upcomingIDs = Set(upcoming.map(\.id))
      suffix = entries.drop(while: { !upcomingIDs.contains($0.id) })
    }
    let rebuilt = suffix.filter { !omitted.contains($0.id) }
    guard rebuilt != upcoming else { return false }
    upcoming = rebuilt
    return true
  }

  mutating func enqueue(_ entry: PlaybackReference, first: Bool) {
    if first {
      inserted.insert(entry, at: 0)
    } else {
      inserted.append(entry)
    }
  }

  mutating func removeQueueItem(_ id: String) -> Bool {
    if let index = inserted.firstIndex(where: { $0.id == id }) {
      inserted.remove(at: index)
      return true
    }
    if let index = upcoming.firstIndex(where: { $0.id == id }) {
      upcoming.remove(at: index)
      omitted.insert(id)
      return true
    }
    return false
  }

  /// Reorders Play Next items. The continuation follows the context's playback order.
  mutating func moveQueueItems(fromOffsets offsets: IndexSet, toOffset destination: Int) -> Bool {
    guard let last = offsets.last, last < inserted.count, (0...inserted.count).contains(destination)
    else { return false }
    let moved = offsets.map { inserted[$0] }
    let target = destination - offsets.count(in: 0..<destination)
    var reordered = inserted.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
    reordered.insert(contentsOf: moved, at: target)
    guard reordered != inserted else { return false }
    inserted = reordered
    return true
  }

  /// Moves to `id`, or to the next item when `id` is nil, at its beginning. Play Next items
  /// come before the continuation, which passes over the items it's done with. Returns false
  /// when `id` is not queued.
  mutating func advance(
    to id: String? = nil, now: Date, skipping isDone: (PlaybackReference) -> Bool = { _ in false }
  ) -> Bool {
    if let index = inserted.firstIndex(where: { id == nil || id == $0.id }) {
      current = inserted.remove(at: index)
    } else if let index = upcoming.firstIndex(where: { id == nil ? !isDone($0) : id == $0.id }) {
      let next = upcoming[index]
      current = next
      anchor = next
      upcoming.removeFirst(index + 1)
    } else if id == nil {
      current = nil
    } else {
      return false
    }
    position = 0
    updatedAt = now
    return true
  }

  var referencedEpisodeIDs: Set<String> {
    var ids = Set([anchor.episodeID])
    if let current { ids.insert(current.episodeID) }
    ids.formUnion(inserted.map(\.episodeID))
    ids.formUnion(upcoming.map(\.episodeID))
    return ids
  }
}
