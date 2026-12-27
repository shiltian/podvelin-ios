import Foundation
import OSLog
import Observation
import SwiftData

/// Keeps the watch's lists up to date with the iPhone's, and takes in what you did on the watch.
@MainActor
final class WatchLink {
  private static let log = Logger(category: "WatchLink")
  private static let continuePlayingLimit = 5
  private static let upNextLimit = 10
  private nonisolated static let listLimit = 20
  private static let showLimit = 40
  private static let receivedKey = "watchReceivedThrough"

  /// Saves or unsaves an episode, as its menu does.
  var onToggleSave: ((Episode) -> Void)?
  /// Follows or unfollows a show, which may be new here.
  var onSetFollowed: ((PodcastShow, Bool) async throws -> Void)?
  /// Stores a show and its episodes.
  var onLoadShow: ((PodcastShow) async throws -> Void)?
  private let playback: PlaybackController
  private let newEpisodes: EpisodeList
  private let latest: EpisodeList
  private let saved: EpisodeList
  /// Finds the followed shows, so following one sends the lists again.
  private let followed: EpisodeList
  private let context: ModelContext
  private let defaults: UserDefaults
  private let onListening: () -> Void
  private var channel: WatchChannel?
  private var updates: Task<Void, Never>?
  private var receiving: Task<Void, Never>?
  /// The time of the latest change on the watch taken in here. It's kept, as the system delivers
  /// the watch's last message again at each launch, when you may have changed things since.
  private(set) var receivedThrough: Date? {
    didSet { defaults.set(receivedThrough, forKey: Self.receivedKey) }
  }
  /// The saves and follows taken in from a message that couldn't all be.
  private var handled: [String: Date] = [:]

  /// `onListening` is called after listening on the watch changed what's stored.
  init(
    playback: PlaybackController, newEpisodes: EpisodeList, context: ModelContext,
    defaults: UserDefaults = .standard, onListening: @escaping () -> Void = {}
  ) {
    self.playback = playback
    self.newEpisodes = newEpisodes
    self.context = context
    self.defaults = defaults
    receivedThrough = defaults.object(forKey: Self.receivedKey) as? Date
    followed = EpisodeList(context: context) { try $0.fetchIdentifiers(LibraryQuery.followedShows) }
    latest = EpisodeList(context: context) {
      try EpisodeList.latest(in: $0, limit: 2 * Self.listLimit)
    }
    saved = EpisodeList(context: context) { context in
      var saved = LibraryQuery.savedEpisodes
      saved.fetchLimit = 2 * Self.listLimit
      saved.includePendingChanges = false
      return try context.fetchIdentifiers(saved)
    }
    self.onListening = onListening
  }

  isolated deinit { updates?.cancel() }

  func activate() {
    let channel = WatchChannel(
      onReceive: { [weak self] data in self?.receive(data) },
      onReady: { [weak self] in self?.follow() })
    self.channel = channel
    channel.activate()
  }

  /// The lists the watch shows. It plays audio files, so video and HLS are left out.
  var library: WatchLibrary {
    // Some of the first ones may be left out.
    let continuations = playback.queue.continuations(limit: 2 * Self.continuePlayingLimit)
      .filter(\.episode.keepsStream).prefix(Self.continuePlayingLimit)
    let queued = playback.queue.items(limit: 2 * Self.upNextLimit)
      .map(\.entry.episode).filter(\.keepsStream).prefix(Self.upNextLimit)
    func listings(of list: EpisodeList) -> [WatchEpisode] {
      list.episodes(limit: 2 * Self.listLimit).filter(\.keepsStream).prefix(Self.listLimit).map {
        listing(of: $0, at: $0.progress, listenedAt: $0.lastListenedAt)
      }
    }
    return WatchLibrary(
      continuePlaying: continuations.map {
        listing(of: $0.episode, at: $0.position, listenedAt: $0.updatedAt)
      },
      upNext: queued.map {
        listing(of: $0, at: $0.progress, listenedAt: $0.lastListenedAt)
      },
      newEpisodes: listings(of: newEpisodes), latest: listings(of: latest),
      saved: listings(of: saved), shows: shows, defaultRate: playback.defaultRate,
      receivedThrough: receivedThrough)
  }

  private var shows: [WatchShow] {
    guard followed.identifiers?.isEmpty == false else { return [] }
    var query = LibraryQuery.followedShows
    query.fetchLimit = Self.showLimit
    return ((try? context.fetch(query)) ?? []).map { show in
      // The watch reads the rest from the show's feed.
      let listing = PodcastShow(
        id: show.id, title: show.title, author: show.author, summary: "", feedURL: show.feedURL,
        artworkURL: show.artworkURL, directoryID: show.directoryID, isSerial: show.isSerial)
      return WatchShow(show: listing, rate: show.playbackRate ?? playback.defaultRate)
    }
  }

  private func listing(
    of episode: Episode, at position: Double, listenedAt: Date?
  ) -> WatchEpisode {
    WatchEpisode(
      id: episode.id, title: episode.title, showTitle: episode.showTitle,
      audioURL: episode.audioURL, audioMediaType: episode.audioMediaType,
      artworkURL: episode.effectiveArtworkURL, publishedAt: episode.publishedAt,
      duration: episode.knownDuration, rate: episode.show?.playbackRate ?? playback.defaultRate,
      position: position, listenedAt: listenedAt,
      isSaved: episode.isSaved, isPlayed: episode.isPlayed,
      showID: episode.show?.id)
  }

  /// Sends the lists now and as they change, while there's a watch with Podvelin.
  private func follow() {
    updates?.cancel()
    updates = nil
    guard let channel, channel.hasCounterpart else { return }
    latest.findNow()
    saved.findNow()
    followed.findNow()
    updates = Task { [weak self] in
      var sent: WatchLibrary?
      for await library in Observations({ [weak self] in self?.library }) {
        guard !Task.isCancelled, let library else { return }
        if library != sent, self?.send(library) == true { sent = library }
      }
    }
  }

  @discardableResult
  private func send(_ library: WatchLibrary) -> Bool {
    guard let channel, let fitted = try? library.fitted() else { return false }
    return channel.send(fitted)
  }

  private func receive(_ data: Data) {
    do {
      let report = try WatchMessage.decode(WatchReport.self, from: data)
      // One at a time, as a message can wait for a show to load.
      receiving = Task { [weak self, receiving] in
        await receiving?.value
        await self?.receive(report)
      }
    } catch {
      Self.log.error("Could not read what the watch sent: \(error.localizedDescription)")
    }
  }

  /// Takes in what you did on the watch, oldest first. Listening that's newer here stays.
  /// If a show it needs can't load, the watch sends it all again later.
  func receive(_ report: WatchReport) async {
    guard let last = report.through else { return }
    var isComplete = true
    for follow in report.follows where isNew(follow.date, key: "follow:" + follow.show.id) {
      do {
        try await onSetFollowed?(follow.show, follow.isFollowed)
        handled["follow:" + follow.show.id] = follow.date
      } catch {
        Self.log.error("Could not follow a show: \(error.localizedDescription)")
        isComplete = false
      }
    }
    let unknown = report.shows.filter { playback.queue.episode(id: $0.key) == nil }
    for show in Set(unknown.values) {
      do {
        try await onLoadShow?(show)
      } catch {
        Self.log.error("Could not load a show: \(error.localizedDescription)")
        isComplete = false
      }
    }
    for record in report.listening.sorted(by: { $0.date < $1.date }) {
      playback.listenedOnWatch(record)
    }
    for save in report.saves where isNew(save.date, key: "save:" + save.episodeID) {
      guard let episode = playback.queue.episode(id: save.episodeID) else { continue }
      handled["save:" + save.episodeID] = save.date
      if episode.isSaved != save.isSaved { onToggleSave?(episode) }
    }
    onListening()
    guard isComplete else { return }
    receivedThrough = max(last, receivedThrough ?? .distantPast)
    handled = [:]
    // The watch lets go of what it sent once it hears that it arrived.
    send(library)
  }

  private func isNew(_ date: Date, key: String) -> Bool {
    date > max(receivedThrough ?? .distantPast, handled[key] ?? .distantPast)
  }
}
