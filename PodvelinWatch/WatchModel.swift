import Foundation
import OSLog
import Observation

/// Connects the watch's lists, its downloads, its player, and the iPhone.
@MainActor
@Observable
final class WatchModel {
  static let shared = WatchModel()
  private static let log = Logger(category: "Model")

  private(set) var shelf: WatchShelf
  let downloads: WatchDownloads
  let player = WatchPlayer()
  let catalog = WatchCatalog()
  /// The open pages. The app opens on Home.
  var path: [WatchPage] = [.home]
  @ObservationIgnored private let file: URL
  @ObservationIgnored private var channel: WatchChannel?

  private init() {
    let support = URL.applicationSupportDirectory.appending(
      path: "Podvelin", directoryHint: .isDirectory)
    try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    file = support.appending(path: "Shelf.json")
    shelf =
      (try? Data(contentsOf: file)).flatMap {
        try? JSONDecoder().decode(WatchShelf.self, from: $0)
      } ?? WatchShelf()
    downloads = WatchDownloads(
      directory: support.appending(path: "Downloads", directoryHint: .isDirectory))
    player.onProgress = { [weak self] in self?.record($0) }
    player.onFinish = { [weak self] in self?.playNext(after: $0) }
    let channel = WatchChannel(
      onReceive: { [weak self] data in self?.receive(data) },
      onReady: { [weak self] in self?.report() })
    self.channel = channel
    channel.activate()
  }

  func becameActive() {
    downloads.retryFailures()
    updateDownloads()
  }

  func showNowPlaying() {
    if path.last != .nowPlaying { path.append(.nowPlaying) }
  }

  /// Plays an episode from its download, or else streams it.
  func play(_ episode: WatchEpisode) {
    guard player.episode?.id != episode.id else {
      if !player.isPlaybackRequested { player.play() }
      return
    }
    player.play(episode, from: downloads.file(for: episode) ?? episode.audioURL)
  }

  /// The episodes on the watch.
  var downloaded: [WatchEpisode] {
    shelf.episodes.filter { downloads.file(for: $0) != nil }
  }

  func download(_ episode: WatchEpisode) {
    shelf.keep(episode)
    save()
    downloads.download(episode, requested: true)
  }

  func removeDownload(of episode: WatchEpisode) {
    shelf.removeDownload(of: episode)
    save()
    updateDownloads()
  }

  /// Remembers an episode from a show's page, for the iPhone, before you do something with it.
  func find(_ episode: WatchEpisode, in show: PodcastShow) { shelf.find(episode, in: show) }

  func toggleFollow(_ show: PodcastShow) {
    shelf.setFollowed(!isFollowed(show), show)
    save()
    report()
  }

  func isFollowed(_ show: PodcastShow) -> Bool { shelf.shows.contains { $0.id == show.id } }

  func toggleSave(_ episode: WatchEpisode) {
    shelf.setSaved(!episode.isSaved, episode)
    save()
    report()
  }

  func markPlayed(_ episode: WatchEpisode) {
    if player.episode?.id == episode.id { player.stop() }
    record(
      WatchPlayer.Progress(
        listening: WatchListening(
          episodeID: episode.id, position: 0, duration: episode.duration, isFinished: true,
          date: .now),
        isSettled: true))
  }

  private func playNext(after episode: WatchEpisode) {
    guard let next = shelf.next(after: episode.id, where: { downloads.file(for: $0) != nil }),
      let file = downloads.file(for: next)
    else { return }
    player.play(next, from: file)
  }

  private func receive(_ data: Data) {
    do {
      shelf.receive(try WatchMessage.decode(WatchLibrary.self, from: data))
      save()
      updateDownloads()
    } catch {
      Self.log.error("Could not read what the iPhone sent: \(error.localizedDescription)")
    }
  }

  private func record(_ progress: WatchPlayer.Progress) {
    shelf.record(progress.listening)
    save()
    if progress.isSettled { report() }
    if progress.listening.isFinished { updateDownloads() }
  }

  /// Sends the iPhone what you did, which it may take in much later.
  private func report() {
    let report = shelf.report
    if !report.isEmpty { channel?.send(report) }
  }

  private func updateDownloads() {
    var kept = shelf.kept.map(\.id)
    if let playing = player.episode?.id { kept.append(playing) }
    downloads.update(for: shelf.automaticDownloads, keeping: kept)
  }

  private func save() {
    do {
      try JSONEncoder().encode(shelf).write(to: file, options: .atomic)
    } catch {
      Self.log.error("Could not save the lists: \(error.localizedDescription)")
    }
  }
}
