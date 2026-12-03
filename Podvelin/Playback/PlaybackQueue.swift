import Foundation
import Observation
import SwiftData

/// Owns every context's saved place, continuation, and Play Next items, and which context
/// is active. It is the only writer of `PlaybackContextRecord`.
@MainActor
@Observable
final class PlaybackQueue {
  private let context: ModelContext
  private(set) var records: [PlaybackContextRecord]

  init(context: ModelContext) {
    self.context = context
    records = (try? context.fetch(FetchDescriptor<PlaybackContextRecord>())) ?? []
    restoreCheckpoints()
  }

  var active: PlaybackContextRecord? { records.first(where: \.isActive) }
  var activeContext: PlaybackContextID? { active.flatMap { PlaybackContextID(key: $0.key) } }

  /// The current occurrence of the active context.
  var current: PlaybackEntry? {
    guard let reference = active?.state.current else { return nil }
    return entry(for: reference)
  }

  /// Play Next items, then the continuation of the active context.
  var items: [PlaybackQueueItem] { items(limit: nil) }

  /// The first queue items. Only their episodes are fetched.
  func items(limit: Int?) -> [PlaybackQueueItem] {
    guard let state = active?.state else { return [] }
    let references =
      state.inserted.map { ($0, true) } + state.upcoming.map { ($0, false) }
    let shown = limit.map { references.prefix($0) } ?? references[...]
    let episodes = self.episodes(ids: Set(shown.map(\.0.episodeID)))
    return shown.compactMap { reference, isManual in
      episodes[reference.episodeID].map {
        PlaybackQueueItem(entry: PlaybackEntry(episode: $0, id: reference.id), isManual: isManual)
      }
    }
  }

  func record(for id: PlaybackContextID) -> PlaybackContextRecord? {
    let key = id.key
    return records.first { $0.key == key }
  }

  func resumePoint(for id: PlaybackContextID) -> PlaybackResumePoint? {
    guard let record = record(for: id), let place = place(of: record) else { return nil }
    return PlaybackResumePoint(
      context: id, entry: place.entry,
      position: position(in: place.state, as: id, of: place.entry.episode),
      updatedAt: place.state.updatedAt)
  }

  /// Where an occurrence starts: its context's place when that holds it, otherwise the
  /// episode's latest progress from any context. Rows show it and playback starts there.
  func startPosition(for episode: Episode, as occurrence: PlaybackOccurrence? = nil) -> Double {
    guard let occurrence, let record = record(for: occurrence.context),
      record.state.current?.id == occurrence.entryID, !isDone(with: episode, in: record)
    else { return episode.progress }
    return position(in: record.state, as: occurrence.context, of: episode)
  }

  /// A context's place: its current occurrence, or the next one when it's done with that
  /// episode.
  private func place(of record: PlaybackContextRecord) -> (
    state: ContextPlayback, entry: PlaybackEntry
  )? {
    var state = record.state
    guard let entry = state.current.flatMap(entry(for:)) else { return nil }
    guard isDone(with: entry.episode, in: record) else { return (state, entry) }
    guard advance(&state, now: state.updatedAt), let next = state.current.flatMap(self.entry(for:))
    else { return nil }
    return (state, next)
  }

  /// Whether a context is done with an episode it holds. One you marked played is done in
  /// every context, as finishing it is in the context that played it. The active context
  /// holds what the player loaded, which moves on by itself.
  private func isDone(with episode: Episode, in record: PlaybackContextRecord) -> Bool {
    episode.isMarkedPlayed && !record.isActive
  }

  /// The position a context holds its current episode at. A standalone episode has no place
  /// of its own: it's wherever you last listened to the episode.
  private func position(
    in state: ContextPlayback, as id: PlaybackContextID, of episode: Episode
  ) -> Double {
    if case .episode = id { return episode.progress }
    return state.position
  }

  /// Unfinished episodes, newest activity first: each context's place, and episodes with
  /// listening progress that no context currently holds. An episode two contexts hold is
  /// listed once, where you last listened to it.
  var continuations: [PlaybackContinuation] {
    var items: [PlaybackContinuation] = records.compactMap { record in
      guard let id = PlaybackContextID(key: record.key), let point = resumePoint(for: id),
        point.position > 0 || record.isActive
      else { return nil }
      return PlaybackContinuation(
        entry: point.entry, position: point.position, updatedAt: point.updatedAt, context: id)
    }
    // A show or playlist can move on while earlier episodes still have listening progress.
    let represented = Set(items.map(\.episode.id))
    let inProgress = FetchDescriptor<Episode>(predicate: #Predicate { $0.progress > 0 })
    for episode in (try? context.fetch(inProgress)) ?? [] where !represented.contains(episode.id) {
      items.append(
        PlaybackContinuation(
          entry: PlaybackEntry(episode: episode), position: episode.progress,
          updatedAt: episode.lastListenedAt ?? .distantPast, context: nil))
    }
    var listed = Set<String>()
    return items.sorted { $0.updatedAt > $1.updatedAt }.filter {
      listed.insert($0.episode.id).inserted
    }
  }

  /// Whether a context other than a finished one still holds the episode partway through.
  func hasUnfinishedContext(for episode: Episode) -> Bool {
    records.contains { record in
      guard record.state.current?.episodeID == episode.id, !isDone(with: episode, in: record),
        let id = PlaybackContextID(key: record.key)
      else { return false }
      return position(in: record.state, as: id, of: episode) > 0
    }
  }

  /// Every episode a context refers to, so the catalog keeps them.
  var referencedEpisodeIDs: Set<String> {
    records.reduce(into: []) { $0.formUnion($1.state.referencedEpisodeIDs) }
  }

  // MARK: Changes

  /// Starts a context at one of its entries, at a position or else where the episode
  /// starts.
  @discardableResult
  func start(
    _ id: PlaybackContextID, entries: [PlaybackEntry], startingAt entryID: String,
    position: Double? = nil, now: Date = .now
  ) -> Bool {
    let existing = record(for: id)
    guard let entry = entries.first(where: { $0.id == entryID }),
      let state = ContextPlayback(
        entries: entries.map(\.reference), startingAt: entryID,
        position: position ?? startPosition(for: entry.episode), now: now,
        keeping: existing?.state.inserted ?? [])
    else { return false }
    if let existing {
      existing.state = state
      activate(existing)
    } else {
      let record = PlaybackContextRecord(context: id, state: state)
      context.insert(record)
      records.append(record)
      activate(record)
    }
    return true
  }

  /// Makes a context's place active, continuing after an episode it's done with.
  func resume(_ id: PlaybackContextID, now: Date = .now) -> Bool {
    guard let record = record(for: id), let place = place(of: record) else { return false }
    var state = place.state
    state.position = position(in: state, as: id, of: place.entry.episode)
    state.updatedAt = now
    record.state = state
    activate(record)
    return true
  }

  /// Brings a context's upcoming episodes up to date. The entries are only built when the
  /// context has a saved place.
  @discardableResult
  func updateContinuation(
    for id: PlaybackContextID, entries: @autoclosure () -> [PlaybackEntry]
  ) -> Bool {
    guard let record = record(for: id) else { return false }
    var state = record.state
    guard state.updateContinuation(entries().map(\.reference)) else { return false }
    record.state = state
    return true
  }

  func enqueue(_ episode: Episode, first: Bool) -> Bool {
    guard let active, active.state.current != nil else { return false }
    active.state.enqueue(
      PlaybackReference(id: UUID().uuidString, episodeID: episode.id), first: first)
    return true
  }

  func removeQueueItem(_ id: String) -> Bool {
    guard let active else { return false }
    var state = active.state
    guard state.removeQueueItem(id) else { return false }
    active.state = state
    return true
  }

  func moveQueueItems(fromOffsets offsets: IndexSet, toOffset destination: Int) -> Bool {
    guard let active else { return false }
    var state = active.state
    guard state.moveQueueItems(fromOffsets: offsets, toOffset: destination) else { return false }
    active.state = state
    return true
  }

  /// Moves the active context to its next or a queued occurrence.
  func advance(to id: String? = nil, now: Date = .now) -> Bool {
    guard let active, active.state.current != nil else { return false }
    var state = active.state
    guard advance(&state, to: id, now: now) else { return false }
    active.state = state
    return true
  }

  /// Records a position in the active context and on the episode itself. A place that
  /// neither played nor moved since, as when the app leaves the screen with nothing playing,
  /// records nothing, so the episode isn't listened to again.
  func checkpoint(_ position: Double, duration: TimeInterval?, now: Date = .now) {
    guard let active, position.isFinite, position >= 0 else { return }
    let played = active.checkpoint.map { $0.entryID == active.state.current?.id } ?? false
    guard played || position != active.state.position else { return }
    active.state.position = position
    active.state.updatedAt = now
    if active.checkpoint != nil { active.checkpoint = nil }
    recordEpisodeProgress(position, duration: duration, now: now)
  }

  /// Records a position while playing as the active context's checkpoint. The context's
  /// place, which shares its stored value with the queue, and the episode, which lists of
  /// episodes observe, are saved when playback pauses or moves, so steady listening rewrites
  /// neither. The first checkpoint of an occurrence also records the episode, so it joins
  /// your history as you start listening.
  func recordProgress(_ position: Double, duration: TimeInterval?, now: Date = .now) {
    guard let active, let reference = active.state.current, position.isFinite, position >= 0
    else { return }
    if active.checkpoint?.entryID != reference.id {
      recordEpisodeProgress(position, duration: duration, now: now)
    }
    active.checkpoint = PlaybackCheckpoint(
      entryID: reference.id, position: position, recordedAt: now)
  }

  private func recordEpisodeProgress(_ position: Double, duration: TimeInterval?, now: Date) {
    guard let reference = active?.state.current else { return }
    episode(id: reference.episodeID)?.recordProgress(position, duration: duration, at: now)
  }

  /// If the app ended while playing, a context's checkpoint is newer than its place and the
  /// episode's progress. It counts only for the occurrence it was recorded for, so a played
  /// episode's replay keeps its position and marking an episode played elsewhere doesn't
  /// move the place.
  private func restoreCheckpoints() {
    for record in records {
      guard let checkpoint = record.checkpoint else { continue }
      if let current = record.state.current, checkpoint.entryID == current.id,
        checkpoint.recordedAt > record.state.updatedAt
      {
        record.state.position = checkpoint.position
        record.state.updatedAt = checkpoint.recordedAt
        episode(id: current.episodeID)?.restoreProgress(
          checkpoint.position, at: checkpoint.recordedAt)
      }
      record.checkpoint = nil
    }
  }

  func removeContext(_ id: PlaybackContextID) {
    guard let record = record(for: id) else { return }
    records.removeAll { $0 === record }
    context.delete(record)
  }

  func save() throws {
    try context.save()
  }

  // MARK: Lookup

  func episode(id: String) -> Episode? {
    var descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.id == id })
    descriptor.fetchLimit = 1
    return try? context.fetch(descriptor).first
  }

  private func episodes(ids: Set<String>) -> [String: Episode] {
    guard !ids.isEmpty else { return [:] }
    let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { ids.contains($0.id) })
    let found = (try? context.fetch(descriptor)) ?? []
    return Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
  }

  /// Moves a context's state on, to where its next episode starts. Its continuation passes
  /// over episodes marked played and ones no longer stored; Play Next items play as queued.
  private func advance(_ state: inout ContextPlayback, to id: String? = nil, now: Date) -> Bool {
    let isDone = { (reference: PlaybackReference) in
      self.episode(id: reference.episodeID)?.isMarkedPlayed ?? true
    }
    guard state.advance(to: id, now: now, skipping: isDone) else { return false }
    if let next = state.current.flatMap({ episode(id: $0.episodeID) }) {
      state.position = startPosition(for: next)
    }
    return true
  }

  private func entry(for reference: PlaybackReference) -> PlaybackEntry? {
    episode(id: reference.episodeID).map { PlaybackEntry(episode: $0, id: reference.id) }
  }

  private func activate(_ record: PlaybackContextRecord) {
    for other in records where other.isActive && other !== record { other.isActive = false }
    if !record.isActive { record.isActive = true }
  }
}
