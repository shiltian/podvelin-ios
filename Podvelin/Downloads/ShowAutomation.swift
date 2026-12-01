import Foundation
import OSLog
import SwiftData
import UserNotifications

/// Keeps followed shows' automatic downloads and new-episode notifications in line with
/// their settings, using the episodes already in the store.
@MainActor
final class ShowAutomation {
  private static let log = Logger(category: "ShowAutomation")
  /// Played automatic downloads stay for a day in case you go back to them.
  private static let playedGracePeriod: TimeInterval = 24 * 3_600

  private let context: ModelContext
  private let library: Library
  private let downloads: DownloadManager
  private let playback: PlaybackController
  private var maintenance: Task<Void, Never>?
  private var needsMaintenance = false
  private var notifying = Set<String>()

  init(
    context: ModelContext, library: Library, downloads: DownloadManager,
    playback: PlaybackController
  ) {
    self.context = context
    self.library = library
    self.downloads = downloads
    self.playback = playback
    downloads.onAutomaticSlotReleased = { [weak self] in self?.scheduleMaintenance() }
  }

  isolated deinit {
    maintenance?.cancel()
  }

  var followedShows: [Show] {
    let descriptor = FetchDescriptor<Show>(predicate: #Predicate { $0.followedAt != nil })
    return (try? context.fetch(descriptor)) ?? []
  }

  /// Whether a followed show needs background feed checks.
  var needsBackgroundRefresh: Bool {
    downloads.hasAutomaticDownloads
      || followedShows.contains { library.feedPreferences(for: $0).checksForUpdates }
  }

  func scheduleMaintenance() {
    needsMaintenance = true
    guard maintenance == nil else { return }
    maintenance = Task { [weak self] in await self?.maintain() }
  }

  func reconcile() async {
    scheduleMaintenance()
    await maintenance?.value
  }

  /// The episodes a followed show's rule keeps downloaded right now.
  func plannedDownloads(for show: Show, at date: Date = .now) -> [Episode] {
    library.feedPreferences(for: show).downloads.episodes(in: show.listedEpisodes, at: date)
  }

  func setNotifications(_ enabled: Bool, for show: Show) async throws {
    if enabled {
      let granted = try await UNUserNotificationCenter.current().requestAuthorization(
        options: [.alert, .sound])
      guard granted else { throw NotificationPermissionDenied() }
    }
    try library.setEpisodeNotifications(enabled, for: show)
  }

  private func maintain() async {
    defer { maintenance = nil }
    while needsMaintenance, !Task.isCancelled {
      needsMaintenance = false
      let now = Date.now
      let shows = followedShows
      let planned = Dictionary(
        shows.map { ($0.id, Set(plannedDownloads(for: $0, at: now).map(\.id))) },
        uniquingKeysWith: { first, _ in first })
      do {
        try downloads.pruneAutomatic(pinned: playback.activeLocalURL) {
          shouldRemove($0, planned: planned, at: now)
        }
      } catch {
        Self.log.error("Could not update automatic downloads: \(error.localizedDescription)")
      }
      queueDownloads(for: shows, at: now)
      for show in shows { await notifyAboutReleases(in: show, at: now) }
    }
  }

  private func shouldRemove(
    _ download: Download, planned: [String: Set<String>], at date: Date
  ) -> Bool {
    guard let episode = download.episode, let show = episode.show else { return true }
    guard !episode.isSaved, !playback.isCurrent(episode.id) else { return false }
    if library.removesPlayedDownloads(for: show), let played = episode.playedAt,
      date.timeIntervalSince(played) >= Self.playedGracePeriod,
      !playback.queue.hasUnfinishedContext(for: episode)
    {
      return true
    }
    let rule = library.feedPreferences(for: show).downloads
    // Turning automatic downloads off stops pending transfers and keeps finished files.
    if rule.policy == .off { return download.status == .transferring }
    if let cutoff = rule.policy.cutoff(at: date), let published = episode.publishedAt {
      return published < cutoff
    }
    if rule.policy.episodeLimit != nil {
      return planned[show.id]?.contains(episode.id) != true
    }
    return false
  }

  private func queueDownloads(for shows: [Show], at date: Date) {
    for show in shows {
      for episode in plannedDownloads(for: show, at: date) where !episode.isPlayed {
        guard downloads.hasAutomaticCapacity, !Task.isCancelled else { return }
        do {
          try downloads.startAutomatically(episode)
        } catch {
          Self.log.error("Could not start an automatic download: \(error.localizedDescription)")
          return
        }
      }
    }
  }

  private func notifyAboutReleases(in show: Show, at now: Date) async {
    guard let after = show.notifiesAfter, notifying.insert(show.id).inserted else { return }
    defer { notifying.remove(show.id) }
    let releases = show.listedEpisodes.filter {
      guard let published = $0.publishedAt else { return false }
      return published > after && published <= now
    }
    guard
      let newest = releases.max(by: {
        ($0.publishedAt ?? .distantPast) < ($1.publishedAt ?? .distantPast)
      }),
      let published = newest.publishedAt
    else { return }

    let center = UNUserNotificationCenter.current()
    let status = await center.notificationSettings().authorizationStatus
    guard status == .authorized || status == .provisional else { return }
    let id = "new-episode-" + newest.id
    let pending = await center.pendingNotificationRequests().contains { $0.identifier == id }
    let delivered =
      pending
      ? false : await center.deliveredNotifications().contains { $0.request.identifier == id }
    guard !Task.isCancelled, show.notifiesAfter == after else { return }
    do {
      if !pending, !delivered {
        let content = UNMutableNotificationContent()
        content.title = show.title
        content.body =
          releases.count == 1
          ? newest.title : String(localized: "\(releases.count) new episodes")
        content.sound = .default
        content.threadIdentifier = "show-" + show.id
        try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
      }
      show.notifiesAfter = published
      try context.save()
    } catch {
      Self.log.error("Could not schedule an episode notification: \(error.localizedDescription)")
    }
  }
}

private struct NotificationPermissionDenied: LocalizedError {
  var errorDescription: String? {
    String(
      localized: "Allow notifications for Podvelin in iPhone Settings to get new episode alerts.")
  }
}
