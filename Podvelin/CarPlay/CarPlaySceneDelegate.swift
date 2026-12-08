import CarPlay
import OSLog
import Observation
import SwiftData
import SwiftUI
import UIKit

@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate,
  CPInterfaceControllerDelegate, CPTabBarTemplateDelegate, CPNowPlayingTemplateObserver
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

  /// A row's visible content and what selecting it does.
  private struct ListRow {
    struct Content: Equatable {
      /// What the row stands for, such as an episode, or a continuation with its place.
      let id: AnyHashable
      let title: String
      var detail: String? = nil
      var symbol: String? = nil
      var artwork: Artwork? = nil
      var disclosure = false
      var isPlaying = false
    }

    let content: Content
    let action: (CarPlaySceneDelegate, @escaping () -> Void) -> Void
  }

  /// A row's artwork, and the show its placeholder is drawn for, as on iPhone. The placeholder
  /// keeps the artwork's place while it loads, or shows when there's none.
  private struct Artwork: Equatable {
    let url: URL?
    let title: String

    init(_ episode: Episode) {
      url = episode.effectiveArtworkURL
      title = episode.showTitle
    }

    init(_ show: Show) {
      url = show.artworkURL
      title = show.title
    }
  }

  private struct RowGroup {
    var header: String? = nil
    let rows: [ListRow]

    var shown: Shown { Shown(header: header, rows: rows.map(\.content)) }

    struct Shown: Equatable {
      let header: String?
      let rows: [ListRow.Content]

      /// Whether the group lists the same things, so its items can show the new content.
      func listsSameRows(as other: Shown) -> Bool {
        header == other.header && rows.map(\.id) == other.rows.map(\.id)
      }
    }
  }

  /// A list that follows the store and playback. Its rows are worked out again after each
  /// change while it's on screen, and when it comes back into view. When what they show
  /// changes, such as a finished download or a title the publisher edited, its items change
  /// in place while it lists the same things, and are replaced otherwise.
  private struct LiveList {
    weak var template: CPListTemplate?
    let groups: (CarPlaySceneDelegate) -> [RowGroup]
    var shown: [RowGroup.Shown]?
    var items: [[CPListItem]] = []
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
  private var storeChanges: Task<Void, Never>?
  private var showLoad: Task<Void, Never>?
  private var pendingPlayback: Task<Void, Never>?
  private var playbackRequest: UUID?
  private var deferredSections: [ObjectIdentifier: (CPListTemplate, [CPListSection])] = [:]
  private var liveLists: [LiveList] = []
  private var listLimit = 0
  /// The car screen's scale, which list images are made for.
  private var displayScale: CGFloat = 1
  /// Artwork placeholders made for the car screen, by their color.
  private var placeholders: [Color: UIImage] = [:]

  func templateApplicationScene(
    _ templateApplicationScene: CPTemplateApplicationScene,
    didConnect interfaceController: CPInterfaceController
  ) {
    disconnect()
    self.interfaceController = interfaceController
    listLimit = CPListTemplate.maximumItemCount
    displayScale = max(1, interfaceController.carTraitCollection.displayScale)
    let home = list(String(localized: "Home"), empty: String(localized: "Loading Episodes"))
    let library = list(String(localized: "Library"), empty: String(localized: "Loading Library"))
    home.tabImage = UIImage(systemName: "house")
    library.tabImage = UIImage(systemName: "books.vertical")
    home.showsSpinnerWhileEmpty = true
    library.showsSpinnerWhileEmpty = true
    CPNowPlayingTemplate.shared.add(self)
    CPNowPlayingTemplate.shared.updateNowPlayingButtons([
      CPNowPlayingPlaybackRateButton { [model] _ in model.playback.stepRate() }
    ])
    CPNowPlayingTemplate.shared.isUpNextButtonEnabled = true
    CPNowPlayingTemplate.shared.isAlbumArtistButtonEnabled = true
    let tabs = CPTabBarTemplate(templates: [home, library])
    tabs.delegate = self
    interfaceController.delegate = self
    interfaceController.setRootTemplate(tabs, animated: false, completion: Self.reportFailure)

    startup = Task { [weak self, model] in
      guard let self, !Task.isCancelled else { return }
      library.showsSpinnerWhileEmpty = false
      library.updateSections(
        self.sections(
          LibraryPage.allCases.prefix(self.listLimit).map { page in
            self.row(
              ListRow.Content(
                id: page.title, title: page.title, symbol: page.symbol, disclosure: true)
            ) { $0.open(page) }
          }))
      home.showsSpinnerWhileEmpty = false
      home.emptyViewTitleVariants = [String(localized: "No Recent Episodes")]
      self.observePlayback(in: home)
      await model.downloads.reconcile()
      await model.refreshFollowedShows()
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
    storeChanges?.cancel()
    showLoad?.cancel()
    pendingPlayback?.cancel()
    startup = nil
    observations = nil
    storeChanges = nil
    showLoad = nil
    pendingPlayback = nil
    playbackRequest = nil
    deferredSections.removeAll()
    liveLists.removeAll()
    placeholders.removeAll()
    interfaceController = nil
    CPNowPlayingTemplate.shared.remove(self)
    CPNowPlayingTemplate.shared.isUpNextButtonEnabled = false
    CPNowPlayingTemplate.shared.isAlbumArtistButtonEnabled = false
  }

  /// Keeps the followed list on screen current as playback and the store change.
  private func observePlayback(in home: CPListTemplate) {
    follow(home, groups: { $0.homeGroups() })
    storeChanges = Task { [weak self] in
      for await _ in NotificationCenter.default.notifications(named: ModelContext.didSave) {
        guard let self, !Task.isCancelled else { return }
        self.refreshLists()
      }
    }
    let limit = listLimit
    observations = Task { [weak self, model] in
      let updates = Observations {
        (
          Selection(model.playback), model.playback.isPlaying,
          model.playback.queue.items(limit: limit).map(\.id),
          model.newEpisodes.identifiers
        )
      }
      for await _ in updates {
        guard let self, !Task.isCancelled else { return }
        self.refreshLists()
      }
    }
  }

  /// Makes a list that follows the store and playback.
  private func liveList(
    _ title: String, empty: String, groups: @escaping (CarPlaySceneDelegate) -> [RowGroup]
  ) -> CPListTemplate {
    let current = groups(self)
    let items = items(for: current)
    let template = CPListTemplate(title: title, sections: sections(current, items: items))
    template.emptyViewTitleVariants = [empty]
    liveLists.append(
      LiveList(template: template, groups: groups, shown: current.map(\.shown), items: items))
    return template
  }

  private func follow(
    _ template: CPListTemplate, groups: @escaping (CarPlaySceneDelegate) -> [RowGroup]
  ) {
    liveLists.append(LiveList(template: template, groups: groups))
    refresh(template)
  }

  /// Redraws the followed list on screen if its rows show something new. Lists out of sight
  /// catch up as they come back into view.
  private func refreshLists() {
    if let top = interfaceController?.topTemplate { refresh(top) }
  }

  func templateWillAppear(_ aTemplate: CPTemplate, animated: Bool) {
    refresh(aTemplate)
  }

  func tabBarTemplate(_ tabBarTemplate: CPTabBarTemplate, didSelect selectedTemplate: CPTemplate) {
    refresh(selectedTemplate)
  }

  /// Redraws a followed list, or the selected tab's, if its rows show something new.
  private func refresh(_ shown: CPTemplate) {
    let template = (shown as? CPTabBarTemplate)?.selectedTemplate ?? shown
    // A list stops following once CarPlay lets go of it.
    liveLists.removeAll { $0.template == nil }
    guard let index = liveLists.firstIndex(where: { $0.template === template }),
      let list = liveLists[index].template
    else { return }
    let current = liveLists[index].groups(self)
    let rows = current.map(\.shown)
    let previous = liveLists[index].shown
    guard rows != previous else { return }
    liveLists[index].shown = rows
    if let previous, previous.count == rows.count,
      zip(previous, rows).allSatisfy({ $0.listsSameRows(as: $1) })
    {
      for (group, (old, items)) in zip(current, zip(previous, liveLists[index].items)) {
        for (row, (content, item)) in zip(group.rows, zip(old.rows, items))
        where row.content != content {
          update(item, from: content, to: row)
        }
      }
    } else {
      let items = items(for: current)
      liveLists[index].items = items
      update(list, sections: sections(current, items: items))
    }
  }

  private func homeGroups() -> [RowGroup] {
    let limit = min(16, listLimit)
    let playback = model.playback
    let latest = model.newEpisodes.episodes(limit: limit)
    let resumeLimit = latest.isEmpty ? limit : (limit + 1) / 2
    let continuing = playback.queue.continuations(limit: resumeLimit)
    let resume = continuing.map { point in
      playbackRow(
        ListRow.Content(
          id: point, title: point.episode.title,
          detail: model.contextName(point.context) ?? point.episode.showTitle,
          artwork: Artwork(point.episode)),
        target: .continuation(point))
    }
    let resumed = Set(continuing.map(\.episode.id))
    let new = latest.lazy.filter { !resumed.contains($0.id) }.prefix(limit - resume.count)
      .map { self.episodeRow($0) }
    return [
      RowGroup(header: String(localized: "Continue Playing"), rows: resume),
      RowGroup(header: String(localized: "New Episodes"), rows: Array(new)),
    ]
  }

  private func open(_ page: LibraryPage) {
    show(liveList(page.title, empty: page.emptyTitle) { [RowGroup(rows: $0.rows(of: page))] })
  }

  private func rows(of page: LibraryPage) -> [ListRow] {
    switch page {
    case .downloads:
      fetch(LibraryQuery.downloads).lazy
        .compactMap { $0.status == .available ? $0.episode : nil }
        .prefix(listLimit).map { self.episodeRow($0) }
    case .saved:
      fetch(LibraryQuery.savedEpisodes).prefix(listLimit).map { episodeRow($0) }
    case .shows:
      fetch(LibraryQuery.followedShows).prefix(listLimit).map { show in
        row(
          ListRow.Content(
            id: show.id, title: show.title, detail: show.author, artwork: Artwork(show),
            disclosure: true)
        ) { $0.open(show) }
      }
    case .playlists:
      fetch(LibraryQuery.playlists).prefix(listLimit).map { playlist in
        row(ListRow.Content(id: playlist.id, title: playlist.name, disclosure: true)) {
          $0.open(playlist)
        }
      }
    }
  }

  /// Opens a show's list, which waits while its feed loads if it has no episodes yet.
  private func open(_ show: Show) {
    let template = liveList(show.title, empty: String(localized: "Loading Episodes")) {
      $0.groups(of: show)
    }
    template.showsSpinnerWhileEmpty = true
    self.show(template)
    showLoad?.cancel()
    showLoad = Task { [weak template, model] in
      let loaded = (try? await model.refresh(show)) != nil
      guard !Task.isCancelled, let template else { return }
      template.showsSpinnerWhileEmpty = false
      template.emptyViewTitleVariants = [
        loaded ? String(localized: "No Episodes") : String(localized: "Episodes Unavailable")
      ]
    }
  }

  /// The show's Resume or Play row, as on iPhone, then its episodes.
  private func groups(of show: Show) -> [RowGroup] {
    guard show.modelContext != nil, !show.isDeleted else { return [] }
    let context = PlaybackContextID.show(show.id)
    let orders = model.library.orders(for: show)
    let episodes = show.episodes(in: orders.display, limit: listLimit - 1).map { episode in
      playbackRow(
        ListRow.Content(id: episode.id, title: episode.title, artwork: Artwork(episode)),
        target: .occurrence(episode, PlaybackOccurrence(context: context, entryID: episode.id)))
    }
    return placeGroups(
      context, playTitle: String(localized: "Play"), order: orders.playback, episodes: episodes)
  }

  private func open(_ playlist: Playlist) {
    show(
      liveList(playlist.name, empty: String(localized: "No Episodes")) {
        $0.groups(of: playlist)
      })
  }

  /// The playlist's Resume or Play row, as on iPhone, then its episodes.
  private func groups(of playlist: Playlist) -> [RowGroup] {
    guard playlist.modelContext != nil, !playlist.isDeleted else { return [] }
    let context = PlaybackContextID.playlist(playlist.id)
    let items = model.library.items(in: playlist, order: playlist.displayOrder)
      .prefix(listLimit - 1)
    let episodes = items.compactMap { item -> ListRow? in
      guard let episode = item.episode else { return nil }
      return playbackRow(
        ListRow.Content(
          id: item.id, title: episode.title, detail: episode.showTitle,
          artwork: Artwork(episode)),
        target: .occurrence(
          episode, PlaybackOccurrence(context: context, entryID: item.id.uuidString)))
    }
    return placeGroups(
      context, playTitle: String(localized: "Play Playlist"), order: playlist.playbackOrder,
      episodes: episodes)
  }

  /// A show's or playlist's Resume or Play row, then its episodes. With neither a place to
  /// resume nor episodes, the list is empty.
  private func placeGroups(
    _ context: PlaybackContextID, playTitle: String, order: EpisodeOrder, episodes: [ListRow]
  ) -> [RowGroup] {
    let playback = model.playback
    let point = playback.queue.resumePoint(for: context)
    let isLoaded = playback.isLoaded(.place(context))
    let resumes = playback.resumes(context)
    guard resumes || !episodes.isEmpty else { return [] }
    // While it plays, the row is marked playing instead of showing a time that keeps moving.
    let place = playbackRow(
      ListRow.Content(
        id: context, title: resumes ? String(localized: "Resume") : playTitle,
        detail: point.map {
          isLoaded && playback.isPlaying
            ? $0.entry.episode.title
            : String(localized: "\($0.entry.episode.title) · At \(PodvelinStyle.time($0.position))")
        } ?? String(localized: "Playback order: \(order.title)"),
        symbol: "play.circle"),
      target: .place(context))
    return [
      RowGroup(rows: [place]),
      RowGroup(header: String(localized: "Episodes"), rows: episodes),
    ]
  }

  private func fetch<Model: PersistentModel>(_ descriptor: FetchDescriptor<Model>) -> [Model] {
    (try? model.container.mainContext.fetch(descriptor)) ?? []
  }

  private func episodeRow(_ episode: Episode) -> ListRow {
    playbackRow(
      ListRow.Content(
        id: episode.id, title: episode.title, detail: episode.showTitle,
        artwork: Artwork(episode)),
      target: .episode(episode))
  }

  nonisolated func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate)
  {
    Task { @MainActor [weak self] in self?.showQueue() }
  }

  /// The show name on Now Playing opens the show, as on iPhone.
  nonisolated func nowPlayingTemplateAlbumArtistButtonTapped(
    _ nowPlayingTemplate: CPNowPlayingTemplate
  ) {
    Task { @MainActor [weak self] in
      guard let self, self.interfaceController != nil,
        let show = self.model.playback.currentEpisode?.show
      else { return }
      self.open(show)
    }
  }

  private func showQueue() {
    guard interfaceController != nil else { return }
    show(
      liveList(String(localized: "Up Next"), empty: String(localized: "Queue Is Empty")) {
        [RowGroup(rows: $0.queueRows())]
      })
  }

  private func queueRows() -> [ListRow] {
    model.playback.queue.items(limit: listLimit).map { queued in
      let episode = queued.entry.episode
      return playbackRow(
        ListRow.Content(
          id: queued.id, title: episode.title, detail: episode.showTitle,
          artwork: Artwork(episode)),
        target: .queued(queued))
    }
  }

  /// Plays what a row selects, or continues it when it's loaded, then shows Now Playing once
  /// it plays, or why it couldn't.
  private func startPlayback(
    matching: @escaping (PlaybackController) -> Bool, select: @escaping () -> Void,
    complete: @escaping () -> Void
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
        select()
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
        // Playback that waits for a connection goes on by itself once there's one.
        if playback.isPlaying || playback.isWaitingForConnection {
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

  /// Waits until the selection plays, fails, or stops. The player times out each step of
  /// loading, but not waiting for the network once loaded, so the wait has its own limit and
  /// the selected row stops showing it's busy.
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
      self.startPlayback(matching: { Selection($0) == selection }, select: {}, complete: {})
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

  private func list(_ title: String, empty: String) -> CPListTemplate {
    let template = CPListTemplate(title: title, sections: [])
    template.emptyViewTitleVariants = [empty]
    return template
  }

  private func sections(_ rows: [ListRow]) -> [CPListSection] {
    sections([RowGroup(rows: rows)])
  }

  private func sections(_ groups: [RowGroup]) -> [CPListSection] {
    sections(groups, items: items(for: groups))
  }

  private func sections(_ groups: [RowGroup], items: [[CPListItem]]) -> [CPListSection] {
    zip(groups, items).filter { !$0.0.rows.isEmpty }.map { group, items in
      CPListSection(items: items, header: group.header, sectionIndexTitle: nil)
    }
  }

  private func items(for groups: [RowGroup]) -> [[CPListItem]] {
    groups.map { $0.rows.map(item(for:)) }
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
    _ content: ListRow.Content, action: @escaping (CarPlaySceneDelegate) -> Void
  ) -> ListRow {
    ListRow(content: content) { scene, complete in
      action(scene)
      complete()
    }
  }

  /// A row that plays a target, marked while the target plays.
  private func playbackRow(_ content: ListRow.Content, target: PlaybackTarget) -> ListRow {
    var content = content
    content.isPlaying = model.playback.isPlaying && model.playback.isLoaded(target)
    return ListRow(content: content) { scene, complete in
      let model = scene.model
      scene.startPlayback(
        matching: { $0.isLoaded(target) }, select: { model.play(target) }, complete: complete)
    }
  }

  private func item(for row: ListRow) -> CPListItem {
    let content = row.content
    let item = CPListItem(text: content.title, detailText: content.detail, image: nil)
    showImage(of: content, in: item)
    configure(item, for: row)
    return item
  }

  /// Shows a row's new content in the item that showed the same thing before.
  private func update(_ item: CPListItem, from old: ListRow.Content, to row: ListRow) {
    let content = row.content
    if content.title != old.title { item.setText(content.title) }
    if content.detail != old.detail { item.setDetailText(content.detail) }
    if content.symbol != old.symbol || content.artwork != old.artwork {
      showImage(of: content, in: item, replacing: old)
    }
    configure(item, for: row)
  }

  /// The parts of an item set the same way when it's made and when it's updated.
  private func configure(_ item: CPListItem, for row: ListRow) {
    let accessory: CPListItemAccessoryType = row.content.disclosure ? .disclosureIndicator : .none
    if item.accessoryType != accessory { item.accessoryType = accessory }
    if item.isPlaying != row.content.isPlaying { item.isPlaying = row.content.isPlaying }
    let action = row.action
    item.handler = { [weak self] _, complete in
      guard let self, self.interfaceController != nil else {
        complete()
        return
      }
      action(self, complete)
    }
  }

  /// Shows a row's artwork from the shared artwork cache, or its symbol. Artwork kept in memory
  /// shows at once. Until other artwork loads, the artwork the row showed stays, as on iPhone,
  /// or else its placeholder keeps its place, so the row is as tall before it loads as after.
  private func showImage(
    of content: ListRow.Content, in item: CPListItem, replacing old: ListRow.Content? = nil
  ) {
    let request = content.artwork?.url.map {
      ArtworkStore.Request(url: $0, side: artworkSide, scale: displayScale)
    }
    // Artwork an earlier load brings once the row shows something else isn't shown.
    item.userInfo = request
    guard let artwork = content.artwork else {
      item.setImage(content.symbol.flatMap(UIImage.init(systemName:)))
      return
    }
    guard let request else {
      item.setImage(placeholder(for: artwork.title))
      return
    }
    if let made = ArtworkStore.shared.cachedArtwork(for: request) {
      item.setImage(carImage(made.image))
      return
    }
    let keepsShownArtwork = old?.artwork?.url != nil
    if !keepsShownArtwork { item.setImage(placeholder(for: artwork.title)) }
    Task { [weak self, weak item] in
      let made = await ArtworkStore.shared.artwork(for: request)
      guard let self, let item, item.userInfo as? ArtworkStore.Request == request else { return }
      if let made {
        item.setImage(self.carImage(made.image))
      } else if keepsShownArtwork {
        // Artwork that can't be loaded shows its placeholder, not the artwork it replaces.
        item.setImage(self.placeholder(for: artwork.title))
      }
    }
  }

  /// Artwork made for the car screen.
  private func carImage(_ image: CGImage) -> UIImage {
    UIImage(cgImage: image, scale: displayScale, orientation: .up)
  }

  /// The placeholder iPhone draws for a show's artwork, made for the car screen.
  private func placeholder(for title: String) -> UIImage? {
    let color = PodcastArtwork.placeholderColor(for: title)
    if let image = placeholders[color] { return image }
    let renderer = ImageRenderer(
      content: PodcastArtwork(url: nil, title: title, size: artworkSide, corner: 0))
    renderer.scale = displayScale
    placeholders[color] = renderer.uiImage
    return placeholders[color]
  }

  /// The side of the square a row's artwork fills, in points.
  private var artworkSide: CGFloat {
    let size = CPListItem.maximumImageSize
    return max(size.width, size.height)
  }

  private func show(_ template: CPTemplate) {
    interfaceController?.pushTemplate(template, animated: true, completion: Self.reportFailure)
  }

  private static func reportFailure(_ success: Bool, _ error: (any Error)?) {
    if let error, !success { log.error("CarPlay template failed: \(error.localizedDescription)") }
  }
}
