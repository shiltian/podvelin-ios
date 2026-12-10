import Foundation
import Observation
import SwiftData

/// Owns Up Next, every context's saved place and continuation, and which context is
/// active. It is the only writer of `PlaybackContextRecord` and `UpNextRecord`.
///
/// Up Next holds the episodes you chose with Play Next and Add to Queue, for whatever plays.
/// Each plays on its own once the playing episode ends, and then the show or playlist that
/// was playing continues from its place.
@MainActor
@Observable
final class PlaybackQueue {
  private let context: ModelContext
  private(set) var records: [PlaybackContextRecord]
  private let upNext: UpNextRecord
  @ObservationIgnored private let journal: PlaybackJournal?
  /// The position last recorded while playing, until the context's place has it.
  @ObservationIgnored private var recorded: PlaybackJournal.Entry?

  init(context: ModelContext, journal: PlaybackJournal? = nil) {
    self.context = context
    self.journal = journal
    records = (try? context.fetch(FetchDescriptor<PlaybackContextRecord>())) ?? []
    if let stored = try? context.fetch(FetchDescriptor<UpNextRecord>()).first {
      upNext = stored
    } else {
      upNext = UpNextRecord()
      context.insert(upNext)
    }
    restoreCheckpoints()
  }

  var active: PlaybackContextRecord? { records.first(where: \.isActive) }
  var activeContext: PlaybackContextID? { active.flatMap { PlaybackContextID(key: $0.key) } }

  /// The current occurrence of the active context.
  var current: PlaybackEntry? {
    guard let reference = active?.state.current else { return nil }
    return entry(for: reference)
  }

  /// The context that continues after Up Next: while queued episodes play, the one that
  /// played before them; otherwise the active one.
  private var continuing: PlaybackContextRecord? {
    guard let key = upNext.following else { return active }
    return records.first { $0.key == key }
  }

  var continuingContext: PlaybackContextID? {
    continuing.flatMap { PlaybackContextID(key: $0.key) }
  }

  /// Up Next, then the continuation.
  var items: [PlaybackQueueItem] { items(limit: nil) }

  /// Up Next.
  var queuedItems: [PlaybackQueueItem] { items(limit: upNext.items.count) }

  /// Where the continuing context goes on: its place, while queued episodes play, and its
  /// continuation. It can be long, so `item(for:)` fetches each episode as it's shown.
  var continuation: [PlaybackReference] {
    guard let continuing else { return [] }
    var state = continuing.state
    var references: [PlaybackReference] = []
    if continuing !== active, let place = place(of: continuing) {
      state = place.state
      references.append(place.entry.reference)
    }
    references += state.upcoming
    // What Up Next plays, the context passes over when it gets there.
    let queued = Set(upNext.items.map(\.episodeID))
    return references.filter { !queued.contains($0.episodeID) }
  }

  /// An item of the continuation, unless its episode is no longer stored.
  func item(for reference: PlaybackReference) -> PlaybackQueueItem? {
    entry(for: reference).map { PlaybackQueueItem(entry: $0, isManual: false) }
  }

  /// The first queue items. Only their episodes are fetched.
  func items(limit: Int?) -> [PlaybackQueueItem] {
    let references = upNext.items.map { ($0, true) } + continuation.map { ($0, false) }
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
  private func place(of record: PlaybackContextRecord, among episodes: [String: Episode] = [:]) -> (
    state: ContextPlayback, entry: PlaybackEntry
  )? {
    var state = record.state
    guard let current = state.current else { return nil }
    let found = episodes[current.episodeID].map { PlaybackEntry(episode: $0, id: current.id) }
    guard let entry = found ?? self.entry(for: current) else { return nil }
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
  var continuations: [PlaybackContinuation] { continuations(limit: nil) }

  /// The first unfinished episodes. Their episodes are fetched together.
  func continuations(limit: Int?) -> [PlaybackContinuation] {
    let current = episodes(ids: Set(records.compactMap { $0.state.current?.episodeID }))
    var items: [PlaybackContinuation] = records.compactMap { record in
      guard let id = PlaybackContextID(key: record.key),
        let (state, entry) = place(of: record, among: current)
      else { return nil }
      let position = position(in: state, as: id, of: entry.episode)
      guard position > 0 || record.isActive else { return nil }
      return PlaybackContinuation(
        entry: entry, position: position, updatedAt: state.updatedAt, context: id)
    }
    // A show or playlist can move on while earlier episodes still have listening progress.
    let represented = Set(items.map(\.episode.id))
    // Progress is recorded with when you listened. Sorting by that reads the episodes you've
    // listened to through its index, rather than every stored episode.
    var inProgress = FetchDescriptor<Episode>(
      predicate: #Predicate { $0.lastListenedAt != nil && $0.progress > 0 },
      sortBy: [SortDescriptor(\.lastListenedAt, order: .reverse)])
    inProgress.fetchLimit = limit.map { $0 + represented.count }
    for episode in (try? context.fetch(inProgress)) ?? [] where !represented.contains(episode.id) {
      items.append(
        PlaybackContinuation(
          entry: PlaybackEntry(episode: episode), position: episode.progress,
          updatedAt: episode.lastListenedAt ?? .distantPast, context: nil))
    }
    var listed = Set<String>()
    let listing = items.sorted { $0.updatedAt > $1.updatedAt }.filter {
      listed.insert($0.episode.id).inserted
    }
    return limit.map { Array(listing.prefix($0)) } ?? listing
  }

  /// The episode that plays once the current one is done, as `advance()` chooses it, and where
  /// it starts.
  var next: (episode: Episode, position: Double)? {
    if let queued = upNext.items.lazy.compactMap({ self.episode(id: $0.episodeID) }).first {
      return (queued, startPosition(for: queued))
    }
    guard let continuing else { return nil }
    if continuing !== active {
      guard let place = place(of: continuing), let id = PlaybackContextID(key: continuing.key)
      else { return nil }
      let episode = place.entry.episode
      return (episode, position(in: place.state, as: id, of: episode))
    }
    var state = continuing.state
    guard state.current != nil, advance(&state, now: .now),
      let episode = state.current.flatMap({ self.episode(id: $0.episodeID) })
    else { return nil }
    return (episode, state.position)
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

  /// Every episode Up Next or a context refers to, so the catalog keeps them.
  var referencedEpisodeIDs: Set<String> {
    records.reduce(into: Set(upNext.items.map(\.episodeID))) {
      $0.formUnion($1.state.referencedEpisodeIDs)
    }
  }

  // MARK: Changes

  /// Starts an episode on its own, at a position or else where the episode starts.
  @discardableResult
  func start(_ episode: Episode, position: Double? = nil, now: Date = .now) -> Bool {
    let entry = PlaybackEntry(episode: episode)
    return start(
      .episode(episode.id), entries: [entry], startingAt: entry.id, position: position, now: now)
  }

  /// Starts a context at one of its entries, at a position or else where the episode
  /// starts. It's what continues after Up Next from now on.
  @discardableResult
  func start(
    _ id: PlaybackContextID, entries: [PlaybackEntry], startingAt entryID: String,
    position: Double? = nil, now: Date = .now
  ) -> Bool {
    guard let entry = entries.first(where: { $0.id == entryID }),
      let state = ContextPlayback(
        entries: PlaybackSequence(entries).references(at: entryID), startingAt: entryID,
        position: position ?? startPosition(for: entry.episode), now: now)
    else { return false }
    if let existing = record(for: id) {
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

  /// Makes a context's place active, continuing after an episode it's done with. It's what
  /// continues after Up Next from now on.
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
    for id: PlaybackContextID, entries: @autoclosure () -> PlaybackSequence
  ) -> Bool {
    guard let record = record(for: id) else { return false }
    var state = record.state
    guard state.updateContinuation(entries().references(at: state.anchor.id)) else { return false }
    record.state = state
    return true
  }

  /// Adds an episode to Up Next, first or last, while something plays. An episode already
  /// there moves, so it plays once.
  func enqueue(_ episode: Episode, first: Bool) -> Bool {
    guard let current = active?.state.current else { return false }
    // The playing episode isn't also up next.
    guard current.episodeID != episode.id else { return true }
    var items = upNext.items.filter { $0.episodeID != episode.id }
    let reference = PlaybackReference(id: UUID().uuidString, episodeID: episode.id)
    if first {
      items.insert(reference, at: 0)
    } else {
      items.append(reference)
    }
    upNext.items = items
    return true
  }

  /// Removes an item from Up Next, or leaves it out of the continuation.
  func removeQueueItem(_ id: String) -> Bool {
    if let index = upNext.items.firstIndex(where: { $0.id == id }) {
      upNext.items.remove(at: index)
      return true
    }
    guard let continuing else { return false }
    var state = continuing.state
    if continuing !== active, let place = place(of: continuing), place.entry.id == id {
      // Skipping the place moves it on, as finishing it would.
      state = place.state
      guard advance(&state, now: state.updatedAt) else { return false }
    } else {
      guard state.removeUpcoming(id) else { return false }
    }
    continuing.state = state
    return true
  }

  /// Reorders Up Next. The continuation follows its context's playback order.
  func moveQueueItems(fromOffsets offsets: IndexSet, toOffset destination: Int) -> Bool {
    var items = upNext.items
    guard let last = offsets.last, last < items.count, (0...items.count).contains(destination)
    else { return false }
    items.move(fromOffsets: offsets, toOffset: destination)
    guard items != upNext.items else { return false }
    upNext.items = items
    return true
  }

  /// Empties Up Next. What was playing before it goes on as it would have.
  func clearUpNext() -> Bool {
    guard !upNext.items.isEmpty else { return false }
    upNext.items = []
    return true
  }

  /// Moves on from the playing episode, or to the queue item `id`. Up Next comes first, an
  /// episode at a time; then the continuing context goes on from its place.
  ///
  /// Moving on after an episode also moves its context's place past it. Choosing a queue
  /// item leaves the place where it is, to resume after Up Next.
  func advance(to id: String? = nil, now: Date = .now) -> Bool {
    if id == nil {
      guard let active, active.state.current != nil else { return false }
      var state = active.state
      _ = advance(&state, now: now)
      active.state = state
    }
    while let index = upNext.items.firstIndex(where: { id == nil || $0.id == id }) {
      // An episode no longer stored is passed over.
      if playQueued(upNext.items.remove(at: index), now: now) { return true }
      if id != nil { return false }
    }
    guard let continuing else { return id == nil }
    if continuing !== active {
      upNext.following = nil
      guard var state = place(of: continuing)?.state else { return id == nil }
      if let id, state.current?.id != id {
        guard advance(&state, to: id, now: now) else { return false }
      }
      state.updatedAt = now
      continuing.state = state
      activate(continuing)
      return true
    }
    guard let id else { return true }
    var state = continuing.state
    guard advance(&state, to: id, now: now) else { return false }
    continuing.state = state
    return true
  }

  /// Plays a queued episode on its own, where you last listened to it. The context that
  /// played before it continues after Up Next.
  private func playQueued(_ reference: PlaybackReference, now: Date) -> Bool {
    let following = upNext.following ?? active?.key
    guard let episode = episode(id: reference.episodeID) else { return false }
    start(episode, now: now)
    if upNext.following != following { upNext.following = following }
    if let record = records.first(where: { $0.key == following }) {
      passOver(episode.id, in: record)
    }
    return true
  }

  /// Leaves an episode that played from Up Next out of the context that continues after it,
  /// so it plays once: past it when it's the context's place, and out of its continuation.
  private func passOver(_ episodeID: String, in record: PlaybackContextRecord) {
    var state = record.state
    if let place = place(of: record), place.entry.episode.id == episodeID {
      state = place.state
      guard advance(&state, now: state.updatedAt) else { return }
    }
    for reference in state.upcoming where reference.episodeID == episodeID {
      _ = state.removeUpcoming(reference.id)
    }
    if state != record.state { record.state = state }
  }

  /// Records a position in the active context and on the episode itself. A place that
  /// neither played nor moved since, as when the app leaves the screen with nothing playing,
  /// records nothing, so the episode isn't listened to again.
  func checkpoint(_ position: Double, duration: TimeInterval?, now: Date = .now) {
    guard let active, position.isFinite, position >= 0 else { return }
    let played = isRecorded(active.state.current, in: active)
    guard played || position != active.state.position else { return }
    var state = active.state
    state.position = position
    state.updatedAt = now
    active.state = state
    recorded = nil
    recordEpisodeProgress(position, duration: duration, now: now)
  }

  /// Records a position while playing, in the journal. The context's place, which shares its
  /// stored value with the queue, and the episode, which lists of episodes observe, are saved
  /// when playback pauses or moves, so steady listening rewrites neither. The first position
  /// recorded for an occurrence is also the episode's, so it joins your history as you start
  /// listening.
  func recordProgress(_ position: Double, duration: TimeInterval?, now: Date = .now) {
    guard let active, let reference = active.state.current, position.isFinite, position >= 0
    else { return }
    if !isRecorded(reference, in: active) {
      recordEpisodeProgress(position, duration: duration, now: now)
    }
    let entry = PlaybackJournal.Entry(
      context: active.key,
      checkpoint: PlaybackCheckpoint(entryID: reference.id, position: position, recordedAt: now))
    recorded = entry
    journal?.record(entry)
  }

  /// Whether an occurrence played since its context's place was saved.
  private func isRecorded(
    _ reference: PlaybackReference?, in record: PlaybackContextRecord
  ) -> Bool {
    guard let recorded, let reference else { return false }
    return recorded.context == record.key && recorded.checkpoint.entryID == reference.id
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
    let last = journal?.read()
    for record in records {
      // Versions before the journal kept it with the context.
      let journaled = last?.context == record.key ? last?.checkpoint : nil
      guard let checkpoint = journaled ?? record.checkpoint else { continue }
      if let current = record.state.current, checkpoint.entryID == current.id,
        checkpoint.recordedAt > record.state.updatedAt
      {
        var state = record.state
        state.position = checkpoint.position
        state.updatedAt = checkpoint.recordedAt
        record.state = state
        episode(id: current.episodeID)?.restoreProgress(
          checkpoint.position, at: checkpoint.recordedAt)
      }
      if record.checkpoint != nil { record.checkpoint = nil }
    }
  }

  /// Removes contexts with nothing to come back to: ones that played to their end, and episodes
  /// that played on their own, which keep their place themselves.
  private func removeSpentRecords() {
    let spent = records.filter { record in
      guard !record.isActive, record.key != upNext.following else { return false }
      if case .episode = PlaybackContextID(key: record.key) { return true }
      return record.state.current == nil
    }
    guard !spent.isEmpty else { return }
    records.removeAll { record in spent.contains { $0 === record } }
    for record in spent { context.delete(record) }
  }

  func removeContext(_ id: PlaybackContextID) {
    guard let record = record(for: id) else { return }
    if upNext.following == record.key { upNext.following = nil }
    records.removeAll { $0 === record }
    context.delete(record)
  }

  func save() throws {
    removeSpentRecords()
    if context.hasChanges { try context.save() }
  }

  // MARK: Lookup

  func episode(id: String) -> Episode? {
    context.first(Episode.withID(id))
  }

  private func episodes(ids: Set<String>) -> [String: Episode] {
    guard !ids.isEmpty else { return [:] }
    let found = (try? context.fetch(Episode.withIDs(ids))) ?? []
    return Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
  }

  /// Moves a context's state on, to where its next episode starts. It passes over episodes
  /// marked played or no longer stored since its continuation was brought up to date.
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

  /// Makes a context the one that plays, and takes the episode it plays out of Up Next.
  /// Playing it yourself also makes it what continues after Up Next; `playQueued` restores
  /// what continues after this.
  private func activate(_ record: PlaybackContextRecord) {
    for other in records where other.isActive && other !== record { other.isActive = false }
    if !record.isActive { record.isActive = true }
    if upNext.following != nil { upNext.following = nil }
    if let playing = record.state.current?.episodeID,
      upNext.items.contains(where: { $0.episodeID == playing })
    {
      upNext.items.removeAll { $0.episodeID == playing }
    }
  }
}
