import Foundation

extension Show {
  var metadata: PodcastShow {
    PodcastShow(
      id: id, title: title, author: author, summary: summary, feedURL: feedURL,
      artworkURL: artworkURL, websiteURL: websiteURL, directoryID: directoryID,
      isSerial: isSerial)
  }

  var isFollowed: Bool { followedAt != nil }
  var applePodcastsURL: URL? { metadata.applePodcastsURL }

  /// Episodes the publisher currently lists.
  var listedEpisodes: [Episode] { episodes.filter(\.isListedInFeed) }

  func episodes(in order: EpisodeOrder) -> [Episode] {
    order.arrange(listedEpisodes, date: \.publishedAt, identifier: \.id)
  }

  /// Applies feed or directory metadata, assigning only what changed so unchanged shows
  /// don't notify observers.
  func update(from metadata: PodcastShow) {
    if title != metadata.title, !metadata.title.isEmpty { title = metadata.title }
    if author != metadata.author, !metadata.author.isEmpty { author = metadata.author }
    if summary != metadata.summary, !metadata.summary.isEmpty { summary = metadata.summary }
    if feedURL != metadata.feedURL { feedURL = metadata.feedURL }
    if let artwork = metadata.artworkURL, artworkURL != artwork { artworkURL = artwork }
    if let website = metadata.websiteURL, websiteURL != website { websiteURL = website }
    if let directory = metadata.directoryID, directoryID != directory { directoryID = directory }
    if isSerial != metadata.isSerial { isSerial = metadata.isSerial }
  }
}

extension Episode {
  var showID: String { show?.id ?? "" }
  var showTitle: String { show?.title ?? "" }

  var metadata: PodcastEpisode {
    PodcastEpisode(
      id: id, showID: showID, showTitle: showTitle, title: title, summary: summary,
      audioURL: audioURL, artworkURL: artworkURL, publishedAt: publishedAt, duration: duration,
      transcriptSources: transcriptSources, websiteURL: websiteURL, isVideo: isVideo,
      audioMediaType: audioMediaType, publisherIdentity: publisherIdentity, notes: notes)
  }

  var isPlayed: Bool { playedAt != nil }
  var isSaved: Bool { savedAt != nil }
  var isDownloaded: Bool { download?.status == .available }

  /// The player's measured duration, or the publisher's estimate before playback.
  var knownDuration: TimeInterval? {
    [measuredDuration, duration].lazy.compactMap { $0 }.first { $0.isFinite && $0 > 0 }
  }

  /// The media edition a transcript was aligned to: the downloaded file when there is one.
  var mediaEdition: TranscriptMediaEdition {
    if let download, download.status == .available {
      return TranscriptMediaEdition(audioURL: download.sourceURL, duration: download.sourceDuration)
    }
    return TranscriptMediaEdition(audioURL: audioURL, duration: duration)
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
    if !isListedInFeed { isListedInFeed = true }
  }

  // MARK: Listening

  func recordProgress(_ position: Double, duration: TimeInterval?, at date: Date) {
    progress = position
    if let duration, measuredDuration != duration { measuredDuration = duration }
    lastListenedAt = date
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
    if addingToHistory { lastListenedAt = date }
  }

  /// Whether anything besides the feed refers to this episode, so it must be kept when the
  /// publisher stops listing it or the show leaves the catalog.
  var hasUserState: Bool {
    savedAt != nil || download != nil || !playlistItems.isEmpty || lastListenedAt != nil
      || progress > 0 || playedAt != nil || skipsAutomaticDownload
  }
}
