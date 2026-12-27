import Foundation
import SwiftData

/// Which of a show's episodes a list includes. Shows store the one their pages list, so a
/// change to its cases belongs in a new schema version.
enum EpisodeFilter: String, CaseIterable, Codable, Identifiable, Sendable {
  case all, unplayed, saved, downloaded

  var id: Self { self }
}

/// Fetches a show's listed episodes newest or oldest first, for views and model code alike.
/// Undated episodes come after dated ones in both orders, as `EpisodeOrder` arranges them,
/// so they are a separate fetch. Episodes released together go by their season and number.
/// A serial show's episodes can go in its sequence instead, which the store can't sort by,
/// so `arrange` puts them in it after fetching.
struct EpisodeListing {
  private let showID: String
  let dated: FetchDescriptor<Episode>
  let undated: FetchDescriptor<Episode>
  /// Which way a serial show's sequence runs, when the listing follows one.
  private let sequence: EpisodeOrder?

  /// Shows have no manual order; it lists newest first, or a sequence from its end. `term`
  /// keeps the episodes whose titles contain it.
  init(
    showID: String, order: EpisodeOrder, filter: EpisodeFilter = .all, inSequence: Bool = false,
    matching term: String = ""
  ) {
    self.showID = showID
    sequence = inSequence ? order : nil
    let direction: SortOrder = order == .oldest ? .forward : .reverse
    let numbered = [
      SortDescriptor(\Episode.season, order: direction),
      SortDescriptor(\Episode.episodeNumber, order: direction), SortDescriptor(\Episode.id),
    ]
    dated = Self.descriptor(
      showID: showID, dated: true, filter: filter, term: term,
      sortBy: [SortDescriptor(\.publishedAt, order: direction)] + numbered)
    undated = Self.descriptor(
      showID: showID, dated: false, filter: filter, term: term, sortBy: numbered)
  }

  /// How many of each fetch the first `limit` episodes need. A sequence is arranged after
  /// fetching, so it needs them all.
  func fetchLimit(for limit: Int?) -> Int? { sequence == nil ? limit : nil }

  /// The fetched episodes in the listing's order.
  func arrange(dated: [Episode], undated: [Episode]) -> [Episode] {
    guard let sequence else { return dated + undated }
    let ordered = Self.serialSequence(dated + undated)
    return sequence == .oldest ? ordered : ordered.reversed()
  }

  /// The saved episodes' records' identifiers in the listing's order.
  func identifiers(in context: ModelContext) throws -> [PersistentIdentifier] {
    guard sequence == nil else { return try arranged(in: context).map(\.persistentModelID) }
    var (dated, undated) = (dated, undated)
    dated.includePendingChanges = false
    undated.includePendingChanges = false
    return try context.fetchIdentifiers(dated) + context.fetchIdentifiers(undated)
  }

  /// All the listing's episodes in its order, as a show that started with a filter plays them.
  /// Which are saved or downloaded is fetched, rather than read from each episode.
  func playbackSequence(filter: EpisodeFilter, in context: ModelContext) throws
    -> PlaybackSequence
  {
    let entries = try arranged(in: context).map { PlaybackEntry(episode: $0) }
    guard filter == .saved || filter == .downloaded else {
      return PlaybackSequence(entries) { !$0.isListed(by: filter) }
    }
    let filtered = EpisodeListing(showID: showID, order: .newest, filter: filter)
    let listed = Set(try filtered.arranged(in: context).map(\.id))
    return PlaybackSequence(entries) { !listed.contains($0.id) }
  }

  /// The episodes in the listing's order, with only what that and playing them go by read.
  func arranged(in context: ModelContext) throws -> [Episode] {
    var (dated, undated) = (dated, undated)
    var properties: [PartialKeyPath<Episode>] = [\.id, \.playedAt, \.isMarkedPlayed]
    if sequence != nil { properties += [\.season, \.episodeNumber, \.kind, \.publishedAt] }
    dated.propertiesToFetch = properties
    undated.propertiesToFetch = properties
    return try arrange(dated: context.fetch(dated), undated: context.fetch(undated))
  }

  /// Episodes in a serial show's sequence, which goes by season and number rather than date.
  /// Seasons go in order, and episodes without one come after them. In a season, trailers
  /// without a number come first, then episodes by number, with a bonus after the episode it
  /// shares its number with, then episodes without a number, and bonus episodes without one
  /// last. Others go by date.
  static func serialSequence(_ episodes: [Episode]) -> [Episode] {
    episodes.map { episode in
      let kind = episode.kind ?? .full
      let group =
        switch (kind, episode.episodeNumber != nil) {
        case (.trailer, false): 0
        case (_, true): 1
        case (.full, false): 2
        case (.bonus, false): 3
        }
      let key = (
        episode.season ?? .max, group, episode.episodeNumber ?? 0, kind == .bonus ? 1 : 0,
        episode.publishedAt ?? .distantFuture, episode.id
      )
      return (key, episode)
    }
    .sorted { $0.0 < $1.0 }
    .map(\.1)
  }

  private static func descriptor(
    showID: String, dated: Bool, filter: EpisodeFilter, term: String,
    sortBy: [SortDescriptor<Episode>]
  ) -> FetchDescriptor<Episode> {
    let unplayed = filter == .unplayed
    let saved = filter == .saved
    let downloaded = filter == .downloaded
    let available = Download.Status.available
    let listed = Episode.isListed(in: showID)
    let filtered = #Predicate<Episode> {
      listed.evaluate($0) && ($0.publishedAt != nil) == dated
        && (!unplayed || $0.playedAt == nil) && (!saved || $0.savedAt != nil)
        && (!downloaded || $0.download?.status == available)
    }
    guard !term.isEmpty else { return FetchDescriptor(predicate: filtered, sortBy: sortBy) }
    return FetchDescriptor(
      predicate: #Predicate {
        filtered.evaluate($0) && $0.title.localizedStandardContains(term)
      },
      sortBy: sortBy)
  }
}

/// The record stored under an identifier.
private func record<Model: PersistentModel>(
  where predicate: Predicate<Model>
) -> FetchDescriptor<Model> {
  var descriptor = FetchDescriptor(predicate: predicate)
  descriptor.fetchLimit = 1
  return descriptor
}

extension Show {
  static func withID(_ id: String) -> FetchDescriptor<Show> {
    record(where: #Predicate { $0.id == id })
  }
}

extension Playlist {
  static func withID(_ id: UUID) -> FetchDescriptor<Playlist> {
    record(where: #Predicate { $0.id == id })
  }
}

extension FeedAlias {
  /// The show a feed address belongs to.
  static func of(_ url: URL) -> FetchDescriptor<FeedAlias> {
    let digest = PodcastURL.digest(url.absoluteString)
    return record(where: #Predicate { $0.digest == digest })
  }
}

extension Episode {
  static func withID(_ id: String) -> FetchDescriptor<Episode> {
    record(where: #Predicate { $0.id == id })
  }

  static func withIDs(_ ids: some Sequence<String>) -> FetchDescriptor<Episode> {
    let ids = Set(ids)
    return FetchDescriptor(predicate: #Predicate { ids.contains($0.id) })
  }

  /// Every stored episode of a show, listed or not.
  static func stored(of showID: String) -> FetchDescriptor<Episode> {
    FetchDescriptor(predicate: #Predicate { $0.show != nil && $0.show!.id == showID })
  }

  /// Whether an episode is listed in a show's feed. The show is compared after it's known to
  /// be there, so the store reads the show's episodes through its index: compared through an
  /// optional chain, it would check every stored episode.
  static func isListed(in showID: String) -> Predicate<Episode> {
    #Predicate { $0.show != nil && $0.show!.id == showID && $0.isListedInFeed }
  }

  /// A show's listed episodes in no particular order.
  static func listed(in showID: String) -> FetchDescriptor<Episode> {
    FetchDescriptor(predicate: isListed(in: showID))
  }

  /// A show's listed episodes published after one date and up to another, newest first.
  static func releases(of showID: String, after start: Date, through end: Date)
    -> FetchDescriptor<Episode>
  {
    let listed = isListed(in: showID)
    return FetchDescriptor(
      predicate: #Predicate {
        listed.evaluate($0) && ($0.publishedAt ?? start) > start && ($0.publishedAt ?? end) <= end
      },
      sortBy: [SortDescriptor(\.publishedAt, order: .reverse)])
  }
}

extension Download {
  static func withID(_ id: UUID) -> FetchDescriptor<Download> {
    record(where: #Predicate { $0.id == id })
  }

  /// Every download of a show's episodes, listed or not.
  static func ofShow(_ showID: String) -> FetchDescriptor<Download> {
    FetchDescriptor(predicate: #Predicate { $0.episode?.show?.id == showID })
  }
}

extension Show {
  var metadata: PodcastShow {
    PodcastShow(
      id: id, title: title, author: author, summary: summary, feedURL: feedURL,
      artworkURL: artworkURL, websiteURL: websiteURL, directoryID: directoryID,
      isSerial: isSerial, language: language)
  }

  var isFollowed: Bool { followedAt != nil }

  /// Which of the show's episodes its page lists: the filter you chose, or else a followed
  /// show's unplayed episodes. A show you don't follow lists them all.
  var episodeFilter: EpisodeFilter { chosenEpisodeFilter ?? (isFollowed ? .unplayed : .all) }
  var applePodcastsURL: URL? { metadata.applePodcastsURL }

  /// Episodes the publisher currently lists, newest first.
  var listedEpisodes: [Episode] { episodes(in: .newest) }

  var hasListedEpisodes: Bool { listedEpisodeCount > 0 }

  var listedEpisodeCount: Int { listedEpisodeCount(matching: .all) }

  /// How many of the episodes the publisher lists pass a filter.
  func listedEpisodeCount(matching filter: EpisodeFilter) -> Int {
    guard let modelContext else { return 0 }
    let listing = EpisodeListing(showID: id, order: .newest, filter: filter)
    return [listing.dated, listing.undated].reduce(0) {
      $0 + ((try? modelContext.fetchCount($1)) ?? 0)
    }
  }

  /// Whether any of the show's settings differ from the app's, or you chose which of its
  /// episodes it lists, which the catalog keeps.
  var hasOwnSettings: Bool {
    displayOrder != nil || playbackOrder != nil || automaticDownloads != nil
      || removesPlayedDownloads != nil || notifiesAfter != nil || playbackRate != nil
      || gain != nil || transcribesAutomatically != nil || chosenEpisodeFilter != nil
  }

  /// A record made for a show opened before its feed loaded, with nothing of its own yet.
  var isPlaceholder: Bool { fetchedAt == nil && followedAt == nil && !hasListedEpisodes }

  /// The saved listed episodes newest first, undated ones last, read from the store a few at
  /// a time as they're used, and the undated ones only once the dated ones run out. A batched
  /// read leaves out changes not saved yet.
  var newestEpisodes: some Sequence<Episode> {
    let context = modelContext
    let listing = EpisodeListing(showID: id, order: .newest)
    return [listing.dated, listing.undated].lazy.compactMap { descriptor in
      var saved = descriptor
      saved.includePendingChanges = false
      return try? context?.fetch(saved, batchSize: 10)
    }.joined()
  }

  /// The latest season the show's listed episodes are numbered in, if they are.
  var latestSeason: Int? {
    let listed = Episode.isListed(in: id)
    var descriptor = FetchDescriptor<Episode>(
      predicate: #Predicate { listed.evaluate($0) && $0.season != nil },
      sortBy: [SortDescriptor(\.season, order: .reverse)])
    descriptor.fetchLimit = 1
    return modelContext?.first(descriptor)?.season
  }

  /// The trailer that presents the show: in a serial show the latest season's, and otherwise,
  /// or failing that, the oldest.
  var trailer: Episode? {
    guard let modelContext else { return nil }
    let listed = Episode.isListed(in: id)
    let trailerKind: EpisodeKind? = .trailer
    let descriptor = FetchDescriptor<Episode>(
      predicate: #Predicate { listed.evaluate($0) && $0.kind == trailerKind })
    let trailers = EpisodeOrder.oldest.arrange(
      (try? modelContext.fetch(descriptor)) ?? [], date: \.publishedAt, identifier: \.id)
    guard isSerial, let season = latestSeason else { return trailers.first }
    return trailers.first { $0.season == season } ?? trailers.first
  }

  /// The trailer Play starts for someone who doesn't follow the show yet, to help them discover
  /// it, until it's played.
  var presentedTrailer: Episode? {
    guard !isFollowed, let trailer, !trailer.isPlayed else { return nil }
    return trailer
  }

  /// Where a serial show played in its sequence starts: the first full episode of its latest
  /// season, passing over trailers and bonus episodes.
  static func seasonStart(in sequence: [Episode]) -> Episode? {
    let full = sequence.filter { ($0.kind ?? .full) == .full }
    let season = full.compactMap(\.season).max()
    return full.first { $0.season == season } ?? full.first ?? sequence.first
  }

  /// Whether the show plays from its latest episode, as episodic shows do by default.
  func playsFromLatest(in order: EpisodeOrder) -> Bool { !isSerial && order == .newest }

  /// Where Play starts the show without a place: with its trailer for someone who doesn't
  /// follow it yet, in a serial show played in its sequence at its latest season, and otherwise
  /// at its first episode in the order. It passes over episodes you've played, unless that
  /// leaves none.
  func startingEpisode(in order: EpisodeOrder) -> Episode? {
    if let presentedTrailer { return presentedTrailer }
    if isSerial, order == .oldest {
      guard let modelContext else { return nil }
      let listing = EpisodeListing(showID: id, order: order, inSequence: true)
      let sequence = (try? listing.arranged(in: modelContext)) ?? []
      guard let start = Self.seasonStart(in: sequence) else { return nil }
      return sequence.drop { $0 !== start }.first { !$0.isPlayed } ?? start
    }
    return episodes(in: order, filter: .unplayed, limit: 1).first
      ?? episodes(in: order, limit: 1).first
  }

  /// Whether `startingEpisode` is the show's latest episode because the show plays from it. It
  /// reads whether the latest is played, so a view showing it follows that.
  func startsWithLatest(in order: EpisodeOrder) -> Bool {
    guard playsFromLatest(in: order), presentedTrailer == nil,
      let latest = episodes(in: order, limit: 1).first
    else { return false }
    return !latest.isPlayed || listedEpisodeCount(matching: .unplayed) == 0
  }

  /// The listed episodes in an order.
  func episodes(in order: EpisodeOrder, filter: EpisodeFilter = .all, limit: Int? = nil)
    -> [Episode]
  {
    guard let modelContext else { return [] }
    let listing = EpisodeListing(showID: id, order: order, filter: filter, inSequence: isSerial)
    let fetchLimit = listing.fetchLimit(for: limit)
    var dated = listing.dated
    dated.fetchLimit = fetchLimit
    let datedEpisodes = (try? modelContext.fetch(dated)) ?? []
    var undatedEpisodes: [Episode] = []
    if fetchLimit.map({ datedEpisodes.count < $0 }) ?? true {
      var undated = listing.undated
      undated.fetchLimit = fetchLimit.map { $0 - datedEpisodes.count }
      undatedEpisodes = (try? modelContext.fetch(undated)) ?? []
    }
    let episodes = listing.arrange(dated: datedEpisodes, undated: undatedEpisodes)
    return limit.map { Array(episodes.prefix($0)) } ?? episodes
  }

  /// Applies feed or directory metadata, assigning only what changed so unchanged shows
  /// don't notify observers.
  func update(from metadata: PodcastShow) {
    if title != metadata.title, !metadata.title.isEmpty { title = metadata.title }
    if author != metadata.author, !metadata.author.isEmpty { author = metadata.author }
    if summary != metadata.summary, !metadata.summary.isEmpty { summary = metadata.summary }
    if feedURL != metadata.feedURL { feedURL = metadata.feedURL }
    if let artwork = metadata.artworkURL, artworkURL != artwork {
      // An episode whose artwork is the show's old artwork follows its new artwork, as an
      // episode without its own does.
      if let previous = artworkURL, let modelContext {
        let episodes = (try? modelContext.fetch(Episode.stored(of: id))) ?? []
        for episode in episodes where episode.artworkURL == previous { episode.artworkURL = nil }
      }
      artworkURL = artwork
    }
    if let website = metadata.websiteURL, websiteURL != website { websiteURL = website }
    if let directory = metadata.directoryID, directoryID != directory { directoryID = directory }
    if isSerial != metadata.isSerial { isSerial = metadata.isSerial }
    if let spoken = metadata.language, language != spoken { language = spoken }
  }
}

extension Episode {
  var showID: String { show?.id ?? "" }
  var showTitle: String { show?.title ?? "" }
  /// The artwork shown for the episode: its own, or else its show's.
  var effectiveArtworkURL: URL? { artworkURL ?? show?.artworkURL }

  var metadata: PodcastEpisode {
    PodcastEpisode(
      id: id, showID: showID, showTitle: showTitle, title: title, summary: summary,
      audioURL: audioURL, artworkURL: artworkURL, publishedAt: publishedAt, duration: duration,
      transcriptSources: transcriptSources, websiteURL: websiteURL, isVideo: isVideo,
      audioMediaType: audioMediaType, publisherIdentity: publisherIdentity, notes: notes,
      season: season, episodeNumber: episodeNumber, kind: kind,
      showArtworkURL: show?.artworkURL)
  }

  /// What sets the episode apart in its show's list: Trailer or Bonus, or in a serial show
  /// its season and number.
  var numberLabel: String? {
    switch kind {
    case .trailer: return String(localized: "Trailer")
    case .bonus: return String(localized: "Bonus")
    case .full, nil: break
    }
    guard show?.isSerial == true, let episodeNumber else { return nil }
    guard let season else { return String(localized: "Episode \(episodeNumber)") }
    return String(localized: "S\(season) E\(episodeNumber)")
  }

  var isPlayed: Bool { playedAt != nil }

  /// Whether a context has nothing left to play of the episode. One you marked played is done
  /// everywhere. A show is also done with one you finished, wherever you did; a playlist plays
  /// what you put in it.
  func isDone(in context: PlaybackContextID) -> Bool {
    if case .show = context { return isPlayed }
    return isMarkedPlayed
  }

  /// Whether a show lists the episode with a filter.
  func isListed(by filter: EpisodeFilter) -> Bool {
    switch filter {
    case .all: true
    case .unplayed: !isPlayed
    case .saved: isSaved
    case .downloaded: isDownloaded
    }
  }

  var isSaved: Bool { savedAt != nil }
  var isDownloaded: Bool { download?.status == .available }

  /// Whether the publisher streams the episode as HLS rather than as one media file.
  var isHLS: Bool {
    audioURL.pathExtension.lowercased() == "m3u8"
      || audioMediaType?.lowercased().contains("mpegurl") == true
  }

  /// Whether what streams of the episode is kept. Video isn't, so AirPlay can send its address
  /// to a TV, and the player loads HLS itself.
  var keepsStream: Bool { hasSecureAudio && !isVideo && !isHLS }

  /// The player's measured duration, or the publisher's estimate before playback.
  var knownDuration: TimeInterval? {
    [measuredDuration, duration].lazy.compactMap { $0 }.first { $0.isFinite && $0 > 0 }
  }

  /// The media edition a transcript was aligned to: the downloaded file when there is one.
  var mediaEdition: TranscriptMediaEdition {
    if let download, download.status == .available {
      return TranscriptMediaEdition(audioURL: download.sourceURL, duration: download.sourceDuration)
    }
    return streamEdition
  }

  /// The edition the publisher streams now.
  var streamEdition: TranscriptMediaEdition {
    TranscriptMediaEdition(audioURL: audioURL, duration: duration)
  }

  func update(from metadata: PodcastEpisode) {
    if title != metadata.title { title = metadata.title }
    if summary != metadata.summary { summary = metadata.summary }
    if notes != metadata.notes { notes = metadata.notes }
    if audioURL != metadata.audioURL { audioURL = metadata.audioURL }
    if audioMediaType != metadata.audioMediaType { audioMediaType = metadata.audioMediaType }
    if artworkURL != metadata.artworkURL { artworkURL = metadata.artworkURL }
    if websiteURL != metadata.websiteURL { websiteURL = metadata.websiteURL }
    if publishedAt != metadata.publishedAt { publishedAt = metadata.publishedAt }
    if duration != metadata.duration { duration = metadata.duration }
    if isVideo != metadata.isVideo { isVideo = metadata.isVideo }
    if transcriptSources != metadata.transcriptSources {
      transcriptSources = metadata.transcriptSources
    }
    if publisherIdentity != metadata.publisherIdentity {
      publisherIdentity = metadata.publisherIdentity
    }
    if season != metadata.season { season = metadata.season }
    if episodeNumber != metadata.episodeNumber { episodeNumber = metadata.episodeNumber }
    if kind != metadata.kind { kind = metadata.kind }
    if !isListedInFeed { isListedInFeed = true }
  }

  // MARK: Listening

  /// Records where you are. A played episode you listen to again becomes unplayed, so
  /// progress always means an unfinished episode.
  func recordProgress(_ position: Double, duration: TimeInterval?, at date: Date) {
    progress = position
    if position > 0, playedAt != nil {
      playedAt = nil
      isMarkedPlayed = false
    }
    if let duration, measuredDuration != duration { measuredDuration = duration }
    lastListenedAt = date
  }

  /// When you last listened to the episode or marked it played.
  var lastActivity: Date { max(lastListenedAt ?? .distantPast, playedAt ?? .distantPast) }

  /// Applies a position recorded while playing before the app ended, unless the episode was
  /// listened to or marked played since.
  func restoreProgress(_ position: Double, at date: Date) {
    guard date > lastActivity else { return }
    recordProgress(position, duration: nil, at: date)
  }

  /// Finishing an episode marks it played and clears its position.
  func finish(at date: Date) {
    playedAt = date
    progress = 0
    lastListenedAt = date
  }

  func setPlayed(_ played: Bool, at date: Date, addingToHistory: Bool) {
    playedAt = played ? playedAt ?? date : nil
    isMarkedPlayed = played
    if played { progress = 0 }
    // Marking an episode unplayed isn't listening to it, so its place in history stays.
    if addingToHistory, played { lastListenedAt = date }
  }

  /// Whether anything besides the feed refers to this episode, so it must be kept when the
  /// publisher stops listing it or the show leaves the catalog.
  var hasUserState: Bool {
    savedAt != nil || download != nil || !playlistItems.isEmpty || lastListenedAt != nil
      || progress > 0 || playedAt != nil || skipsAutomaticDownload
  }
}
