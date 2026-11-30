import CarPlay
import OSLog
import Observation
import UIKit

@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate,
  CPNowPlayingTemplateObserver
{
  private enum LibraryPage: CaseIterable {
    case downloads, saved, shows, playlists

    var title: String {
      switch self {
      case .downloads: String(localized: "Downloads")
      case .saved: String(localized: "Saved")
      case .shows: String(localized: "Shows")
      case .playlists: String(localized: "Playlists")
      }
    }

    var symbol: String {
      switch self {
      case .downloads: "arrow.down.circle"
      case .saved: "bookmark"
      case .shows: "waveform"
      case .playlists: "list.bullet"
      }
    }

    var emptyTitle: String {
      switch self {
      case .downloads: String(localized: "No Downloaded Episodes")
      case .saved: String(localized: "No Saved Episodes")
      case .shows: String(localized: "No Followed Shows")
      case .playlists: String(localized: "No Playlists")
      }
    }
  }

  private struct Home: Equatable, Sendable {
    struct ResumeItem: Equatable, Sendable {
      let point: PlaybackContinuation
      let detail: String
      let isPlaying: Bool
    }

    let continuing: [ResumeItem]
    let newEpisodes: [PodcastEpisode]
    let playingID: PodcastEpisode.ID?

    @MainActor init(model: PodvelinModel, limit: Int) {
      let playback = model.playback
      let latest = model.newEpisodes
      let resumeLimit = latest.isEmpty ? limit : (limit + 1) / 2
      continuing = playback.continuations.prefix(resumeLimit).map { point in
        ResumeItem(
          point: point, detail: model.contextName(point.context) ?? point.episode.showTitle,
          isPlaying: playback.isPlaying
            && playback.isCurrent(point.episode.id, as: point.occurrence))
      }
      let resumed = Set(continuing.map(\.point.episode.id))
      newEpisodes = Array(
        latest.lazy.filter { !resumed.contains($0.id) }.prefix(limit - continuing.count))
      playingID = playback.isPlaying ? playback.currentEpisode?.id : nil
    }
  }

  private struct Selection: Equatable, Sendable {
    let context: PlaybackContextID?
    let entryID: String?

    @MainActor init(_ playback: PlaybackController) {
      context = playback.context
      entryID = playback.currentEntryID
    }
  }

  private enum PlaybackStart: Sendable {
    case ready
    case failed(String)
    case stopped, timedOut
  }

  private static let log = Logger(category: "CarPlay")
  private let model = PodvelinDelegate.sharedModel
  private var interfaceController: CPInterfaceController?
  private var startup: Task<Void, Never>?
  private var observations: Task<Void, Never>?
  private var showLoad: Task<Void, Never>?
  private var pendingPlayback: Task<Void, Never>?
  private var playbackRequest: UUID?
  private var deferredSections: [ObjectIdentifier: (CPListTemplate, [CPListSection])] = [:]
  private weak var queueTemplate: CPListTemplate?
  private var listLimit = 0

  func templateApplicationScene(
    _ templateApplicationScene: CPTemplateApplicationScene,
    didConnect interfaceController: CPInterfaceController
  ) {
    disconnect()
    self.interfaceController = interfaceController
    listLimit = CPListTemplate.maximumItemCount
    let home = list(String(localized: "Home"), empty: String(localized: "Loading Episodes"))
    let library = list(String(localized: "Library"), empty: String(localized: "Loading Library"))
    home.tabImage = UIImage(systemName: "house")
    library.tabImage = UIImage(systemName: "books.vertical")
    home.showsSpinnerWhileEmpty = true
    library.showsSpinnerWhileEmpty = true
    CPNowPlayingTemplate.shared.add(self)
    interfaceController.setRootTemplate(
      CPTabBarTemplate(templates: [home, library]), animated: false, completion: Self.reportFailure)

    startup = Task { [weak self, model] in
      async let restoreDownloads: Void = model.downloads.restore()
      await model.restorePlayback()
      await restoreDownloads
      guard let self, !Task.isCancelled else { return }
      library.showsSpinnerWhileEmpty = false
      library.updateSections(
        self.sections(
          LibraryPage.allCases.prefix(self.listLimit).map { page in
            self.row(page.title, symbol: page.symbol, disclosure: true) { $0.open(page) }
          }))
      home.showsSpinnerWhileEmpty = false
      home.emptyViewTitleVariants = [String(localized: "No Recent Episodes")]
      self.observePlayback(in: home)
      async let reconcileDownloads: Void = model.downloads.reconcile()
      await model.loadNewEpisodes()
      await reconcileDownloads
    }
  }

  func templateApplicationScene(
    _ templateApplicationScene: CPTemplateApplicationScene,
    didDisconnectInterfaceController interfaceController: CPInterfaceController
  ) {
    if self.interfaceController === interfaceController { disconnect() }
  }

  private func disconnect() {
    guard interfaceController != nil else { return }
    startup?.cancel()
    observations?.cancel()
    showLoad?.cancel()
    pendingPlayback?.cancel()
    startup = nil
    observations = nil
    showLoad = nil
    pendingPlayback = nil
    playbackRequest = nil
    deferredSections.removeAll()
    queueTemplate = nil
    interfaceController = nil
    CPNowPlayingTemplate.shared.remove(self)
    CPNowPlayingTemplate.shared.isUpNextButtonEnabled = false
  }

  private func observePlayback(in home: CPListTemplate) {
    let limit = listLimit
    observations = Task { [weak self, model] in
      let updates = Observations {
        (Home(model: model, limit: min(16, limit)), Array(model.playback.queue.prefix(limit)))
      }
      var previousHome: Home?
      var previousQueue: [PlaybackQueueItem] = []
      for await (contents, queue) in updates {
        guard let self, !Task.isCancelled else { return }
        if contents != previousHome {
          self.updateHome(home, with: contents)
          previousHome = contents
        }
        if queue != previousQueue {
          if queue.isEmpty != previousQueue.isEmpty {
            CPNowPlayingTemplate.shared.isUpNextButtonEnabled = !queue.isEmpty
          }
          if let template = self.queueTemplate {
            self.update(template, sections: self.sections(self.queueRows(queue)))
          }
          previousQueue = queue
        }
      }
    }
  }

  private func updateHome(_ template: CPListTemplate, with home: Home) {
    let resume = home.continuing.map { entry in
      let item = playbackRow(
        entry.point.episode.title, detail: entry.detail,
        matching: { $0.isCurrent(entry.point.episode.id, as: entry.point.occurrence) },
        select: { await $0.model.playOrPause(entry.point) })
      item.isPlaying = entry.isPlaying
      return item
    }
    let latest = home.newEpisodes.map { episode in
      let item = episodeRow(episode)
      item.isPlaying = episode.id == home.playingID
      return item
    }
    update(
      template,
      sections: sections(resume, header: String(localized: "Continue Playing"))
        + sections(latest, header: String(localized: "New Episodes")))
  }

  private func open(_ page: LibraryPage) {
    let rows: [CPListItem]
    switch page {
    case .downloads:
      rows = model.downloads.all.lazy
        .filter { self.model.downloads.isDownloaded($0.episode.id) }
        .prefix(listLimit).map { self.episodeRow($0.episode) }
    case .saved:
      rows = model.library.savedEpisodes.prefix(listLimit).map { episodeRow($0) }
    case .shows:
      rows = model.library.followedShows.prefix(listLimit).map { show in
        row(show.title, detail: show.author, disclosure: true) { $0.open(show) }
      }
    case .playlists:
      rows = model.library.playlists.prefix(listLimit).map { playlist in
        row(playlist.name, disclosure: true) { $0.openPlaylist(playlist.id) }
      }
    }
    show(list(page.title, empty: page.emptyTitle, rows: rows))
  }

  private func open(_ show: PodcastShow) {
    let template = list(show.title, empty: String(localized: "Loading Episodes"))
    template.showsSpinnerWhileEmpty = true
    self.show(template)
    showLoad?.cancel()
    showLoad = Task { [weak self, weak template, model] in
      let cached = await model.cachedFeed(for: show)
      guard !Task.isCancelled else { return }
      if let cached, let template { self?.updateShow(template, with: cached) }
      do {
        let feed = try await model.feed(for: show)
        guard !Task.isCancelled, let template, feed != cached else { return }
        self?.updateShow(template, with: feed)
      } catch {
        guard !Task.isCancelled, cached == nil else { return }
        template?.showsSpinnerWhileEmpty = false
        template?.emptyViewTitleVariants = [String(localized: "Episodes Unavailable")]
      }
    }
  }

  private func updateShow(_ template: CPListTemplate, with feed: PodcastFeed) {
    let context = PlaybackContextID.show(feed.show.id)
    let rows = feed.episodes(in: model.library.orders(for: feed.show).display).prefix(listLimit).map
    {
      episode in
      playbackRow(
        episode.title,
        matching: {
          $0.isCurrent(episode.id, as: PlaybackOccurrence(context: context, entryID: episode.id))
        },
        select: { $0.model.playOrPause(episode, in: feed) })
    }
    template.showsSpinnerWhileEmpty = false
    template.emptyViewTitleVariants = [String(localized: "No Episodes")]
    update(template, sections: sections(rows))
  }

  private func openPlaylist(_ id: PodcastPlaylist.ID) {
    guard let playlist = model.library.playlist(id: id) else { return }
    let context = PlaybackContextID.playlist(id)
    let rows = model.library.entries(in: playlist, order: playlist.orders.display).prefix(listLimit)
      .map { entry in
        playbackRow(
          entry.episode.title, detail: entry.episode.showTitle,
          matching: {
            $0.isCurrent(
              entry.episode.id,
              as: PlaybackOccurrence(context: context, entryID: entry.id.uuidString))
          },
          select: { scene in
            guard let currentPlaylist = scene.model.library.playlist(id: id) else { return }
            scene.model.playOrPause(entry, in: currentPlaylist)
          })
      }
    show(list(playlist.name, empty: String(localized: "No Episodes"), rows: rows))
  }

  private func episodeRow(_ episode: PodcastEpisode) -> CPListItem {
    playbackRow(
      episode.title, detail: episode.showTitle, matching: { $0.isCurrent(episode.id) },
      select: { $0.model.playOrPause(episode, resumingLatestProgress: true) })
  }

  nonisolated func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate)
  {
    Task { @MainActor [weak self] in self?.showQueue() }
  }

  private func showQueue() {
    guard interfaceController != nil else { return }
    let rows = queueRows(Array(model.playback.queue.prefix(listLimit)))
    let template = list(
      String(localized: "Up Next"), empty: String(localized: "Queue Is Empty"), rows: rows)
    queueTemplate = template
    show(template)
  }

  private func queueRows(_ queue: [PlaybackQueueItem]) -> [CPListItem] {
    queue.map { queued in
      playbackRow(
        queued.entry.episode.title, detail: queued.entry.episode.showTitle,
        matching: { $0.currentEntryID == queued.id },
        select: { scene in
          guard scene.model.playback.queue.contains(where: { $0.id == queued.id }) else { return }
          scene.model.playback.selectQueueItem(queued.id)
        })
    }
  }

  private func startPlayback(
    matching: @escaping (PlaybackController) -> Bool,
    select: @escaping (CarPlaySceneDelegate) async -> Void, complete: @escaping () -> Void
  ) {
    guard let controller = interfaceController else {
      complete()
      return
    }
    let source = controller.topTemplate
    pendingPlayback?.cancel()
    let request = UUID()
    playbackRequest = request
    pendingPlayback = Task { [weak self, model] in
      guard let self, !Task.isCancelled else {
        complete()
        return
      }
      let playback = model.playback
      if matching(playback) {
        if !playback.isPlaybackRequested { playback.togglePlayback() }
      } else {
        await select(self)
      }
      guard !Task.isCancelled, matching(playback) else {
        complete()
        self.finishPlaybackRequest(request)
        return
      }
      let selection = Selection(playback)
      let outcome = await Self.waitForPlayback(playback, selection: selection)
      complete()
      guard self.finishPlaybackRequest(request), !Task.isCancelled,
        self.interfaceController === controller,
        controller.topTemplate === source, Selection(playback) == selection
      else { return }
      switch outcome {
      case .ready:
        if playback.isPlaying { self.showNowPlaying() }
      case .failed(let message):
        if !playback.isPlaybackRequested { self.showPlaybackError(message, for: selection) }
      case .timedOut:
        if playback.isPlaying {
          self.showNowPlaying()
        } else if playback.isPlaybackRequested {
          playback.pause()
          self.showPlaybackError(
            String(localized: "The episode took too long to start."), for: selection)
        }
      case .stopped:
        break
      }
    }
  }

  @discardableResult
  private func finishPlaybackRequest(_ request: UUID) -> Bool {
    guard playbackRequest == request else { return false }
    playbackRequest = nil
    pendingPlayback = nil
    for (template, sections) in deferredSections.values { template.updateSections(sections) }
    deferredSections.removeAll()
    return true
  }

  private static func waitForPlayback(_ playback: PlaybackController, selection: Selection) async
    -> PlaybackStart
  {
    await withTaskGroup(of: PlaybackStart.self) { group in
      group.addTask {
        do { try await Task.sleep(for: .seconds(32)) } catch { return .stopped }
        return .timedOut
      }
      group.addTask { await observePlayback(playback, selection: selection) }
      let outcome = await group.next() ?? .stopped
      group.cancelAll()
      return outcome
    }
  }

  private static func observePlayback(_ playback: PlaybackController, selection: Selection) async
    -> PlaybackStart
  {
    let updates = Observations {
      (Selection(playback), playback.isPlaybackRequested, playback.isPlaying, playback.errorMessage)
    }
    for await (current, requested, playing, error) in updates {
      guard current == selection, !Task.isCancelled else { return .stopped }
      if playing { return .ready }
      if !requested { return error.map(PlaybackStart.failed) ?? .stopped }
    }
    return .stopped
  }

  private func showPlaybackError(_ message: String, for selection: Selection) {
    let retry = CPAlertAction(title: String(localized: "Retry"), style: .default) { [weak self] _ in
      guard let self, Selection(self.model.playback) == selection,
        !self.model.playback.isPlaybackRequested
      else { return }
      self.startPlayback(matching: { Selection($0) == selection }, select: { _ in }, complete: {})
    }
    let close = CPAlertAction(title: String(localized: "Close"), style: .cancel) { _ in }
    let template = CPAlertTemplate(
      titleVariants: [message, String(localized: "Unable to Play Episode")],
      actions: [retry, close])
    interfaceController?.presentTemplate(template, animated: true, completion: Self.reportFailure)
  }

  private func showNowPlaying() {
    guard let controller = interfaceController else { return }
    let nowPlaying = CPNowPlayingTemplate.shared
    if controller.topTemplate === nowPlaying { return }
    if controller.templates.contains(where: { $0 === nowPlaying }) {
      controller.pop(to: nowPlaying, animated: true, completion: Self.reportFailure)
    } else {
      show(nowPlaying)
    }
  }

  private func list(_ title: String, empty: String, rows: [CPListItem] = []) -> CPListTemplate {
    let template = CPListTemplate(title: title, sections: sections(rows))
    template.emptyViewTitleVariants = [empty]
    return template
  }

  private func sections(_ rows: [CPListItem], header: String? = nil) -> [CPListSection] {
    rows.isEmpty ? [] : [CPListSection(items: rows, header: header, sectionIndexTitle: nil)]
  }

  private func update(_ template: CPListTemplate, sections: [CPListSection]) {
    if playbackRequest != nil {
      // A list replacement can remove the selected row and its native activity indicator.
      deferredSections[ObjectIdentifier(template)] = (template, sections)
    } else {
      template.updateSections(sections)
    }
  }

  private func row(
    _ title: String, detail: String? = nil, symbol: String? = nil, disclosure: Bool = false,
    action: @escaping (CarPlaySceneDelegate) -> Void
  ) -> CPListItem {
    selectableRow(title, detail: detail, symbol: symbol, disclosure: disclosure) {
      scene, complete in
      action(scene)
      complete()
    }
  }

  private func playbackRow(
    _ title: String, detail: String? = nil, matching: @escaping (PlaybackController) -> Bool,
    select: @escaping (CarPlaySceneDelegate) async -> Void
  ) -> CPListItem {
    selectableRow(title, detail: detail) { scene, complete in
      scene.startPlayback(matching: matching, select: select, complete: complete)
    }
  }

  private func selectableRow(
    _ title: String, detail: String?, symbol: String? = nil, disclosure: Bool = false,
    action: @escaping (CarPlaySceneDelegate, @escaping () -> Void) -> Void
  ) -> CPListItem {
    let item = CPListItem(
      text: title, detailText: detail, image: symbol.flatMap(UIImage.init(systemName:)))
    item.accessoryType = disclosure ? .disclosureIndicator : .none
    item.handler = { [weak self] _, complete in
      guard let self, self.interfaceController != nil else {
        complete()
        return
      }
      action(self, complete)
    }
    return item
  }

  private func show(_ template: CPTemplate) {
    interfaceController?.pushTemplate(template, animated: true, completion: Self.reportFailure)
  }

  private static func reportFailure(_ success: Bool, _ error: (any Error)?) {
    if let error, !success { log.error("CarPlay template failed: \(error.localizedDescription)") }
  }
}
