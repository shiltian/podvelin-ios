import Foundation
import OSLog
import UserNotifications

@MainActor
final class ShowAutomation {
  private static let log = Logger(subsystem: "com.podvelin.Podvelin", category: "ShowAutomation")
  private static let playedGracePeriod: TimeInterval = 24 * 3_600

  private let library: LibraryStore
  private let downloads: DownloadStore
  private let playback: PlaybackController
  private var plans: [PodcastShow.ID: ShowFeedUpdate] = [:]
  private var schedulingNotifications = Set<PodcastShow.ID>()
  private var maintenance: Task<Void, Never>?
  private var needsMaintenance = false

  init(library: LibraryStore, downloads: DownloadStore, playback: PlaybackController) {
    self.library = library
    self.downloads = downloads
    self.playback = playback
    downloads.onAutomaticSlotReleased = { [weak self] in self?.scheduleMaintenance() }
  }

  func receive(_ updates: [ShowFeedUpdate]) async {
    for update in updates {
      let id = update.show.id
      let rule = update.preferences.downloads
      guard rule.policy != .off, library.feedPreferences(for: id).downloads == rule else {
        continue
      }
      if let previous = plans[id], previous.preferences.downloads == rule,
        previous.fetchedAt > update.fetchedAt
      {
        continue
      }
      plans[id] = update
    }
    scheduleMaintenance()
    for update in updates {
      guard !Task.isCancelled else { return }
      await notifyAboutReleases(in: update)
    }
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

  func plannedDownloadIDs(for id: PodcastShow.ID) -> Set<PodcastEpisode.ID> {
    guard let plan = plans[id],
      plan.preferences.downloads == library.feedPreferences(for: id).downloads
    else { return [] }
    return plan.downloadIDs
  }

  func setNotifications(_ enabled: Bool, for id: PodcastShow.ID) async throws {
    if enabled {
      let center = UNUserNotificationCenter.current()
      let granted = try await center.requestAuthorization(options: [.alert, .sound])
      guard granted else { throw NotificationPermissionDenied() }
    }
    try await library.setEpisodeNotifications(enabled, for: id)
  }

  private func maintain() async {
    defer { maintenance = nil }
    guard playback.isRestored, library.isLoaded, library.loadError == nil else { return }
    await downloads.restore()
    while needsMaintenance && !Task.isCancelled {
      needsMaintenance = false
      let now = Date.now
      plans = plans.filter { id, plan in
        let rule = library.feedPreferences(for: id).downloads
        return rule.policy != .off && rule == plan.preferences.downloads
      }
      if downloads.hasAutomaticDownloads {
        do {
          try await downloads.pruneAutomaticDownloads(
            pinnedURL: { self.playback.activeLocalURL },
            matching: { self.shouldRemove($0, at: now) })
        } catch {
          Self.log.error(
            "Could not update automatic download retention: \(error.localizedDescription)")
        }
      }
      await queueDownloads(at: now)
    }
  }

  private func shouldRemove(_ record: EpisodeDownload, at date: Date) -> Bool {
    let episode = record.episode
    guard !library.isSaved(episode), playback.currentEpisode?.id != episode.id else { return false }
    if library.removesPlayedDownloads(for: episode.showID),
      let played = playback.playedAt(episode.id),
      date.timeIntervalSince(played) >= Self.playedGracePeriod,
      !playback.hasUnfinishedContext(for: episode.id)
    {
      return true
    }

    let rule = library.feedPreferences(for: episode.showID).downloads
    if rule.policy == .off { return record.status == .transferring }
    if let cutoff = rule.policy.cutoff(at: date), let published = episode.publishedAt {
      return published < cutoff
    }
    if rule.policy.episodeLimit != nil, let plan = plans[episode.showID],
      plan.preferences.downloads == rule
    {
      return !plan.downloadIDs.contains(episode.id)
    }
    return false
  }

  private func queueDownloads(at date: Date) async {
    for show in library.followedShows {
      guard let plan = plans[show.id] else { continue }
      for episode in plan.downloads {
        guard downloads.hasAutomaticCapacity, !Task.isCancelled else { return }
        guard downloads.canStartAutomatically(episode.id, at: date), isEligible(episode, in: plan)
        else { continue }
        do {
          try await downloads.startAutomatically(episode) {
            self.isEligible(episode, in: plan)
          }
        } catch {
          Self.log.error("Could not queue an automatic download: \(error.localizedDescription)")
          return
        }
      }
    }
  }

  private func isEligible(_ episode: PodcastEpisode, in plan: ShowFeedUpdate) -> Bool {
    guard let latest = plans[plan.show.id], latest.fetchedAt == plan.fetchedAt,
      library.feedPreferences(for: plan.show.id).downloads == plan.preferences.downloads,
      !playback.isPlayed(episode)
    else { return false }
    if let cutoff = plan.preferences.downloads.policy.cutoff(at: .now) {
      return episode.publishedAt.map { $0 >= cutoff } == true
    }
    return true
  }

  private func notifyAboutReleases(in update: ShowFeedUpdate) async {
    let show = update.show
    guard let releases = update.newReleases, let cursor = update.preferences.notifyAfter,
      library.feedPreferences(for: show.id).notifyAfter == cursor,
      schedulingNotifications.insert(show.id).inserted
    else { return }
    defer { schedulingNotifications.remove(show.id) }

    let center = UNUserNotificationCenter.current()
    let authorization = await center.notificationSettings().authorizationStatus
    guard authorization == .authorized || authorization == .provisional else { return }
    let id = "new-episode-" + releases.newest.id
    let pending = await center.pendingNotificationRequests().contains { $0.identifier == id }
    let delivered =
      pending
      ? false : await center.deliveredNotifications().contains { $0.request.identifier == id }
    guard !Task.isCancelled, library.feedPreferences(for: show.id).notifyAfter == cursor else {
      return
    }
    do {
      if !pending, !delivered {
        let content = UNMutableNotificationContent()
        content.title = show.title
        content.body =
          releases.count == 1
          ? releases.newest.title : String(localized: "\(releases.count) new episodes")
        content.sound = .default
        content.threadIdentifier = "show-" + show.id
        try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
      }
      _ = try await library.advanceNotifications(
        for: show.id, from: cursor, through: releases.publishedAt)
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
