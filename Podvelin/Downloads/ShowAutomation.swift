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

  /// The episodes a followed show's rule keeps downloaded right now. A show that doesn't
  /// download automatically reads none of its episodes.
  func plannedDownloads(for show: Show, at date: Date = .now) -> [Episode] {
    let rule = library.feedPreferences(for: show).downloads
    guard rule.policy != .off else { return [] }
    return rule.episodes(newestFirst: show.newestEpisodes, at: date)
  }

  /// Whether notifications are turned off for Podvelin in Settings.
  func notificationsAreDenied() async -> Bool {
    await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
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
      var planned: [(show: Show, episodes: [Episode])] = []
      for show in shows {
        planned.append((show, plannedDownloads(for: show, at: now)))
        // Other work on the main thread runs between shows.
        await Task.yield()
      }
      // What changed meanwhile starts the plan over, rather than have it remove downloads by
      // rules or episodes that no longer hold.
      if needsMaintenance { continue }
      let plannedIDs = Dictionary(
        planned.map { ($0.show.id, Set($0.episodes.map(\.id))) },
        uniquingKeysWith: { first, _ in first })
      do {
        try downloads.pruneAutomatic(pinned: playback.activeLocalURL) {
          shouldRemove($0, planned: plannedIDs, at: now)
        }
      } catch {
        Self.log.error("Could not update automatic downloads: \(error.localizedDescription)")
      }
      queueDownloads(planned.flatMap(\.episodes))
      for show in shows { await notifyAboutReleases(in: show, at: now) }
    }
  }

  private func shouldRemove(
    _ download: Download, planned: [String: Set<String>], at date: Date
  ) -> Bool {
    guard let episode = download.episode, let show = episode.show else { return true }
    guard !episode.isSaved, !playback.isCurrent(episode.id), !playback.queue.isQueued(episode.id)
    else { return false }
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

  private func queueDownloads(_ episodes: [Episode]) {
    // One a refresh removed while the shows were planned is left out.
    for episode in episodes where episode.modelContext != nil && !episode.isPlayed {
      guard downloads.hasAutomaticCapacity, !Task.isCancelled else { return }
      do {
        try downloads.startAutomatically(episode)
      } catch {
        Self.log.error("Could not start an automatic download: \(error.localizedDescription)")
        return
      }
    }
  }

  private func notifyAboutReleases(in show: Show, at now: Date) async {
    guard let after = show.notifiesAfter, notifying.insert(show.id).inserted else { return }
    defer { notifying.remove(show.id) }
    guard
      let releases = try? context.fetch(Episode.releases(of: show.id, after: after, through: now)),
      let newest = releases.first,
      let published = newest.publishedAt
    else { return }

    let center = UNUserNotificationCenter.current()
    let status = await center.notificationSettings().authorizationStatus
    let allowed = status == .authorized || status == .provisional
    let id = "new-episode-" + newest.id
    let pending = await center.pendingNotificationRequests().contains { $0.identifier == id }
    let delivered =
      pending
      ? false : await center.deliveredNotifications().contains { $0.request.identifier == id }
    guard !Task.isCancelled, show.notifiesAfter == after else { return }
    do {
      // Ones that come out while notifications are off aren't announced once they're on again.
      if allowed, !pending, !delivered {
        let content = UNMutableNotificationContent()
        content.title = show.title
        content.body =
          releases.count == 1
          ? newest.title : String(localized: "\(releases.count) new episodes")
        content.sound = .default
        content.threadIdentifier = "show-" + show.id
        content.userInfo = ReleaseNotification(
          showID: show.id, episodeID: releases.count == 1 ? newest.id : nil
        ).userInfo
        try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
      }
      show.notifiesAfter = published
      try context.save()
    } catch {
      Self.log.error("Could not schedule an episode notification: \(error.localizedDescription)")
    }
  }
}

/// What a new-episode notification opens: its episode, or its show when it's about several.
struct ReleaseNotification: Sendable {
  let showID: String
  let episodeID: String?

  var userInfo: [String: String] {
    var info = ["show": showID]
    info["episode"] = episodeID
    return info
  }

  init(showID: String, episodeID: String?) {
    self.showID = showID
    self.episodeID = episodeID
  }

  init?(userInfo: [AnyHashable: Any]) {
    guard let showID = userInfo["show"] as? String else { return nil }
    self.init(showID: showID, episodeID: userInfo["episode"] as? String)
  }
}

struct NotificationPermissionDenied: LocalizedError {
  var errorDescription: String? {
    String(
      localized: "Allow notifications for Podvelin in Settings to get new episode alerts.")
  }
}
