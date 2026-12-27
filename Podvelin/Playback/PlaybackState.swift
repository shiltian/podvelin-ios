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

  /// The target to keep while something else may play, as a page or sheet does. A Continue
  /// Playing item becomes the episode in its show or playlist, which stays right after the
  /// show or playlist moves on.
  var lasting: PlaybackTarget {
    if case .continuation(let continuation) = self { return continuation.lastingTarget }
    return self
  }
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

  /// What playing the item later plays: the episode in its show or playlist, which stays
  /// right after the show or playlist moves on, or else the episode on its own.
  var lastingTarget: PlaybackTarget {
    guard let occurrence, occurrence.context != .episode(episode.id) else {
      return .episode(episode)
    }
    return .occurrence(episode, occurrence)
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

/// A context's episodes in its playback order, and which of them it passes over.
struct PlaybackSequence: Sendable {
  private let references: [PlaybackReference]
  private let passedOver: Set<String>

  init(_ entries: [PlaybackEntry], passingOver isPassedOver: (Episode) -> Bool = { _ in false }) {
    references = entries.map(\.reference)
    passedOver = Set(entries.map(\.episode).filter(isPassedOver).map(\.id))
  }

  /// What a context at an entry goes by. Episodes it passes over aren't up next either, but it
  /// stays at its own entry.
  func references(at id: String) -> [PlaybackReference] {
    references.filter { $0.id == id || !passedOver.contains($0.episodeID) }
  }
}

/// A position a context recorded while playing one of its occurrences.
struct PlaybackCheckpoint: Codable, Equatable, Sendable {
  let entryID: String
  let position: Double
  let recordedAt: Date
}

/// The stored state of one context: the current occurrence and position, and the
/// continuation built from the context's playback order.
struct ContextPlayback: Codable, Equatable, Sendable {
  var current: PlaybackReference?
  /// The last occurrence taken from the continuation. Order changes rebuild the
  /// continuation from here.
  var anchor: PlaybackReference
  var position: Double
  var updatedAt: Date
  var upcoming: [PlaybackReference]
  /// Continuation items that already played from Up Next. They stay out when the order is rebuilt.
  var omitted: Set<String> = []

  init(
    current: PlaybackReference?, anchor: PlaybackReference, position: Double, updatedAt: Date,
    upcoming: [PlaybackReference]
  ) {
    self.current = current
    self.anchor = anchor
    self.position = position
    self.updatedAt = updatedAt
    self.upcoming = upcoming
  }

  /// Starts at `id` in `entries`.
  init?(entries: [PlaybackReference], startingAt id: String, position: Double, now: Date) {
    guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
    let entry = entries[index]
    self.init(
      current: entry, anchor: entry, position: position, updatedAt: now,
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

  /// Leaves an item out of the continuation, also when the order is rebuilt.
  mutating func removeUpcoming(_ id: String) -> Bool {
    guard let index = upcoming.firstIndex(where: { $0.id == id }) else { return false }
    upcoming.remove(at: index)
    omitted.insert(id)
    return true
  }

  /// Moves to `id`, or to the next item when `id` is nil, at its beginning. The
  /// continuation passes over the items it's done with. Returns false when `id` is not
  /// upcoming.
  mutating func advance(
    to id: String? = nil, now: Date, skipping isDone: (PlaybackReference) -> Bool = { _ in false }
  ) -> Bool {
    if let index = upcoming.firstIndex(where: { id == nil ? !isDone($0) : id == $0.id }) {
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
    ids.formUnion(upcoming.map(\.episodeID))
    return ids
  }
}
