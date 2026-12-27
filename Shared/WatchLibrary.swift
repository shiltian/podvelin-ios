import Foundation

/// An episode the iPhone lists for the watch, and where you are in it.
struct WatchEpisode: Codable, Hashable, Identifiable, Sendable {
  let id: String
  let title: String
  let showTitle: String
  let audioURL: URL
  let audioMediaType: String?
  let artworkURL: URL?
  let publishedAt: Date?
  let duration: TimeInterval?
  /// The speed its show plays at.
  let rate: Double
  var position: Double
  /// When you last listened to it.
  var listenedAt: Date?
  var isSaved = false
  var isPlayed = false
  var showID: String? = nil
}

extension WatchEpisode {
  /// An episode from a show's feed, or nil for one the watch can't play.
  init?(_ episode: PodcastEpisode, rate: Double) {
    guard !episode.isVideo, episode.audioURL.pathExtension.lowercased() != "m3u8",
      episode.audioMediaType?.lowercased().contains("mpegurl") != true
    else { return nil }
    self.init(
      id: episode.id, title: episode.title, showTitle: episode.showTitle,
      audioURL: episode.audioURL, audioMediaType: episode.audioMediaType,
      artworkURL: episode.effectiveArtworkURL, publishedAt: episode.publishedAt,
      duration: episode.duration, rate: rate, position: 0, listenedAt: nil,
      showID: episode.showID)
  }
}

/// A show you follow, and the speed it plays at.
struct WatchShow: Codable, Hashable, Identifiable, Sendable {
  let show: PodcastShow
  let rate: Double

  var id: String { show.id }
}

/// What the iPhone sends the watch. The latest one replaces any before it.
struct WatchLibrary: Codable, Equatable, Sendable {
  var continuePlaying: [WatchEpisode] = []
  var upNext: [WatchEpisode] = []
  /// The iPhone's New Episodes.
  var newEpisodes: [WatchEpisode] = []
  /// The followed shows' episodes, newest first, played ones too.
  var latest: [WatchEpisode] = []
  var saved: [WatchEpisode] = []
  /// The followed shows, the one you followed last first.
  var shows: [WatchShow] = []
  /// The speed other shows play at.
  var defaultRate = 1.0
  /// The time of the latest change on the watch that the iPhone has taken in.
  var receivedThrough: Date?

  /// The lists without the ends of the longest ones, as far as needed for one message.
  func fitted(to limit: Int = WatchMessage.limit) throws -> WatchLibrary {
    var library = self
    while try WatchMessage.encode(library).count > limit {
      let lists: [WritableKeyPath<WatchLibrary, [WatchEpisode]>] = [
        \.latest, \.saved, \.newEpisodes, \.upNext, \.continuePlaying,
      ]
      guard let longest = lists.max(by: { library[keyPath: $0].count < library[keyPath: $1].count }),
        !library[keyPath: longest].isEmpty
      else { return library }
      // A show takes about half an episode's room.
      if library.shows.count > 2 * library[keyPath: longest].count {
        library.shows.removeLast()
      } else {
        library[keyPath: longest].removeLast()
      }
    }
    return library
  }
}

/// How the two apps write what they send each other.
enum WatchMessage {
  /// The system refuses more than 65,536 bytes, its own wrapping included.
  static let limit = 60_000

  /// Compressed, as the lists repeat episodes and addresses.
  static func encode(_ state: some Encodable) throws -> Data {
    try (JSONEncoder().encode(state) as NSData).compressed(using: .zlib) as Data
  }

  static func decode<State: Decodable>(_ type: State.Type, from data: Data) throws -> State {
    try JSONDecoder().decode(type, from: (data as NSData).decompressed(using: .zlib) as Data)
  }
}

/// Where you got to in an episode on the watch. The watch sends the iPhone all of them that it
/// hasn't taken in yet, so none is lost while the two are apart.
struct WatchListening: Codable, Equatable, Sendable {
  let episodeID: String
  let position: Double
  let duration: TimeInterval?
  let isFinished: Bool
  let date: Date
}

/// An episode you saved or unsaved on the watch.
struct WatchSave: Codable, Equatable, Sendable {
  let episodeID: String
  let isSaved: Bool
  let date: Date
}

/// A show you followed or unfollowed on the watch.
struct WatchFollow: Codable, Equatable, Sendable {
  let show: PodcastShow
  let isFollowed: Bool
  let date: Date
}

/// What the watch sends the iPhone: everything you did that it hasn't taken in yet.
struct WatchReport: Codable, Equatable, Sendable {
  var listening: [WatchListening] = []
  var saves: [WatchSave] = []
  var follows: [WatchFollow] = []
  /// The shows of the episodes in it that you found on the watch, by episode.
  var shows: [String: PodcastShow] = [:]

  var isEmpty: Bool { listening.isEmpty && saves.isEmpty && follows.isEmpty }
  var through: Date? {
    (listening.map(\.date) + saves.map(\.date) + follows.map(\.date)).max()
  }
}

/// The watch's lists: the iPhone's, brought up to date with what you listened to on the watch
/// since.
struct WatchShelf: Codable, Equatable, Sendable {
  private(set) var library = WatchLibrary()
  /// When the iPhone's lists last arrived.
  private(set) var updatedAt: Date?
  private(set) var listening: [String: WatchListening] = [:]
  private(set) var saves: [String: WatchSave] = [:]
  private(set) var follows: [String: WatchFollow] = [:]
  /// The episodes you played, saved, or downloaded from a show's page here, which the iPhone may
  /// not know, and their shows.
  private(set) var found: [String: Found] = [:]
  /// The episodes you downloaded yourself, which stay until you finish or remove them.
  private(set) var kept: [WatchEpisode] = []
  /// Listed episodes whose download you removed, which don't download by themselves again.
  private(set) var declined = Set<String>()

  /// Takes in the iPhone's lists. What the iPhone has taken in shows in them from now on.
  mutating func receive(_ library: WatchLibrary, at date: Date = .now) {
    self.library = library
    updatedAt = date
    declined.formIntersection((library.continuePlaying + library.upNext).map(\.id))
    guard let received = library.receivedThrough else { return }
    listening = listening.filter { $0.value.date > received }
    saves = saves.filter { $0.value.date > received }
    follows = follows.filter { $0.value.date > received }
    let keptIDs = Set(kept.map(\.id))
    found = found.filter {
      listening[$0.key] != nil || saves[$0.key] != nil || keptIDs.contains($0.key)
    }
  }

  struct Found: Codable, Equatable, Sendable {
    let episode: WatchEpisode
    let show: PodcastShow
  }

  /// Remembers an episode from a show's page, before you do something with it.
  mutating func find(_ episode: WatchEpisode, in show: PodcastShow) {
    found[episode.id] = Found(episode: episode, show: show)
  }

  mutating func setFollowed(_ isFollowed: Bool, _ show: PodcastShow, on date: Date = .now) {
    follows[show.id] = WatchFollow(show: show, isFollowed: isFollowed, date: date)
  }

  /// The shows you follow, with what you changed here since the iPhone listed them.
  var shows: [WatchShow] {
    let listed = Set(library.shows.map(\.id))
    let added = follows.values.filter { $0.isFollowed && !listed.contains($0.show.id) }
      .sorted { $0.date > $1.date }
      .map { WatchShow(show: $0.show, rate: library.defaultRate) }
    return added + library.shows.filter { follows[$0.id]?.isFollowed ?? true }
  }

  func rate(of show: PodcastShow) -> Double {
    library.shows.first { $0.id == show.id }?.rate ?? library.defaultRate
  }

  mutating func record(_ record: WatchListening) {
    listening[record.episodeID] = record
    if record.isFinished { kept.removeAll { $0.id == record.episodeID } }
  }

  mutating func setSaved(_ isSaved: Bool, _ episode: WatchEpisode, on date: Date = .now) {
    saves[episode.id] = WatchSave(episodeID: episode.id, isSaved: isSaved, date: date)
    // One the iPhone didn't list as saved is shown among them until it does.
    if isSaved, !library.saved.contains(where: { $0.id == episode.id }) {
      library.saved.insert(episode, at: 0)
    }
  }

  mutating func keep(_ episode: WatchEpisode) {
    declined.remove(episode.id)
    if !kept.contains(where: { $0.id == episode.id }) { kept.insert(episode, at: 0) }
  }

  mutating func removeDownload(of episode: WatchEpisode) {
    kept.removeAll { $0.id == episode.id }
    declined.insert(episode.id)
  }

  var report: WatchReport {
    WatchReport(
      listening: Array(listening.values), saves: Array(saves.values),
      follows: Array(follows.values),
      shows: found.filter { listening[$0.key] != nil || saves[$0.key] != nil }
        .mapValues(\.show))
  }

  /// Home: what you're in the middle of, then the new episodes.
  var home: [WatchEpisode] {
    unique(continuePlaying + library.newEpisodes.map(current).filter(isUnstarted))
  }

  var latest: [WatchEpisode] { library.latest.map(current) }
  var saved: [WatchEpisode] { unique(library.saved).map(current).filter(\.isSaved) }

  /// Episodes in progress, the one you listened to last first.
  var continuePlaying: [WatchEpisode] {
    let started = (library.upNext + found.values.map(\.episode)).filter { isStartedHere($0) }
    return unique(library.continuePlaying + started).map(current).filter { !$0.isPlayed }
      .sorted { ($0.listenedAt ?? .distantPast) > ($1.listenedAt ?? .distantPast) }
  }

  /// The queue, without what you started here, which is in Continue Playing.
  var upNext: [WatchEpisode] {
    unique(library.upNext).filter { !isStartedHere($0) }.map(current)
  }

  /// The episodes that download by themselves, in that order.
  var automaticDownloads: [WatchEpisode] {
    unique(continuePlaying + upNext).filter { !declined.contains($0.id) }
  }

  /// Every episode the watch knows of.
  var episodes: [WatchEpisode] {
    unique(continuePlaying + upNext + kept.map(current) + home + saved + latest)
  }

  /// The queue's next episode that can play, once `id` is done.
  func next(after id: String, where canPlay: (WatchEpisode) -> Bool) -> WatchEpisode? {
    upNext.first { $0.id != id && canPlay($0) }
  }

  private func isUnstarted(_ episode: WatchEpisode) -> Bool {
    !episode.isPlayed && !isStartedHere(episode)
  }

  private func isStartedHere(_ episode: WatchEpisode) -> Bool {
    newerListening(to: episode) != nil
  }

  private func newerListening(to episode: WatchEpisode) -> WatchListening? {
    listening[episode.id].flatMap { $0.date > episode.listenedAt ?? .distantPast ? $0 : nil }
  }

  /// The episode with what you did on the watch since the iPhone listed it.
  func current(_ episode: WatchEpisode) -> WatchEpisode {
    var episode = episode
    if let save = saves[episode.id] { episode.isSaved = save.isSaved }
    guard let listening = newerListening(to: episode) else { return episode }
    episode.isPlayed = listening.isFinished
    episode.position = listening.position
    episode.listenedAt = listening.date
    return episode
  }

  private func unique(_ episodes: [WatchEpisode]) -> [WatchEpisode] {
    var seen = Set<String>()
    return episodes.filter { seen.insert($0.id).inserted }
  }
}
