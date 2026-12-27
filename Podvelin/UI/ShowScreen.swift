import SwiftData
import SwiftUI

/// Opens a show from search, a feed address, or the library.
struct ShowScreen: View {
  @Environment(PodvelinModel.self) private var model
  let source: PodcastShow
  @State private var show: Show?
  @State private var failure: String?

  var body: some View {
    Group {
      if let show {
        ShowPage(show: show, scope: .overview, order: model.library.orders(for: show).display) {
          self.show = $0
        }
      } else if let failure {
        ContentUnavailableView {
          Label("Show Unavailable", systemImage: "exclamationmark.circle")
        } description: {
          Text(failure)
        } actions: {
          Button("Try Again") { self.failure = nil }
        }
      } else {
        ProgressView()
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .background(PodvelinStyle.background.ignoresSafeArea())
    .task(id: failure == nil ? source.id : nil) {
      guard failure == nil, show == nil else { return }
      do {
        show = try await model.open(source)
      } catch  where !Task.isCancelled {
        failure = error.localizedDescription
      } catch {}
    }
  }
}

struct ShowEpisodesScreen: View {
  @Environment(PodvelinModel.self) private var model
  let show: Show

  var body: some View {
    ShowPage(show: show, scope: .allEpisodes, order: model.library.orders(for: show).display)
  }
}

/// What See All lists.
private struct ShowEpisodeSearch: Hashable {
  let showID: String
  let order: EpisodeOrder
  let filter: EpisodeFilter
  let inSequence: Bool
  let term: String

  func callAsFunction(in context: ModelContext) throws -> [PersistentIdentifier] {
    try EpisodeListing(
      showID: showID, order: order, filter: filter, inSequence: inSequence, matching: term
    ).identifiers(in: context)
  }
}

private struct ShowPage: View {
  enum Scope {
    case overview, allEpisodes
  }

  private enum BulkAction: Equatable {
    case markPlayed, markUnplayed
    /// Marks the episodes a filter lists.
    case markFiltered(played: Bool, EpisodeFilter)

    var title: LocalizedStringKey {
      switch self {
      case .markPlayed: "Mark All Played"
      case .markUnplayed: "Mark All Unplayed"
      case .markFiltered(let played, _):
        played ? "Mark Filtered as Played" : "Mark Filtered as Unplayed"
      }
    }

    var confirmationTitle: Text {
      switch self {
      case .markPlayed: Text("Mark all episodes as played?")
      case .markUnplayed: Text("Mark all episodes as unplayed?")
      case .markFiltered(let played, let filter):
        played
          ? Text("Mark \(Text(filter.title)) episodes as played?")
          : Text("Mark \(Text(filter.title)) episodes as unplayed?")
      }
    }

    var confirmationMessage: Text {
      switch self {
      case .markPlayed, .markUnplayed: Text("This applies to every episode in the show’s feed.")
      case .markFiltered(_, let filter):
        Text("This applies to every \(Text(filter.title)) episode, not only those on screen.")
      }
    }
  }

  @Environment(PodvelinModel.self) private var model
  @Environment(\.horizontalSizeClass) private var sizeClass
  @Environment(\.dynamicTypeSize) private var typeSize
  @Environment(\.sheet) private var sheet
  @Environment(\.openURL) private var openURL
  let show: Show
  let scope: Scope
  let order: EpisodeOrder
  /// Called when the feed turns out to belong to another stored show.
  let moved: (Show) -> Void
  @Query private var firstEpisode: [Episode]
  @Query private var downloads: [Download]

  @State private var failure: String?
  /// Whether you asked for the last load, rather than opening the page.
  @State private var isRefresh = false
  @State private var loading = false
  @State private var artworkTint: Color?
  @State private var scrolledPastHeader = false
  @State private var expandsSummary = false
  @State private var query = ""
  @State private var list: EpisodeList?
  @State private var bulkAction: BulkAction?
  @State private var removesDownloads: Show?

  init(
    show: Show, scope: Scope, order: EpisodeOrder, moved: @escaping (Show) -> Void = { _ in }
  ) {
    self.show = show
    self.scope = scope
    self.order = order
    self.moved = moved
    var first = Episode.listed(in: show.id)
    first.fetchLimit = 1
    _firstEpisode = Query(first)
    _downloads = Query(Download.ofShow(show.id))
  }

  var body: some View {
    if scope == .allEpisodes {
      content.searchable(
        text: $query, placement: .navigationBarDrawer(displayMode: .always),
        prompt: "Find in this show"
      )
    } else {
      content
    }
  }

  private var hasEpisodes: Bool { !firstEpisode.isEmpty }

  private var filter: EpisodeFilter { model.library.episodeFilter(for: show) }

  /// A search finds any of the show's episodes, whatever the filter.
  private var search: ShowEpisodeSearch {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return ShowEpisodeSearch(
      showID: show.id, order: order, filter: term.isEmpty ? filter : .all,
      inSequence: show.isSerial, term: term)
  }

  private var content: some View {
    // A refresh ends by recording when the feed was fetched, which updates the count.
    let episodeCount = scope == .overview && hasEpisodes ? show.listedEpisodeCount : 0
    // See All counts the episodes it lists.
    let listedCount =
      filter == .all || episodeCount == 0
      ? episodeCount : show.listedEpisodeCount(matching: filter)
    return List {
      if scope == .overview {
        header
          .listRowSeparator(.hidden)
          .listRowBackground(Color.clear)
      }

      if let failure, !hasEpisodes {
        InlineIssue(title: "Feed Unavailable", detail: failure) {
          Task { await load(force: true) }
        }
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
      } else if loading && !hasEpisodes {
        ProgressView("Loading Episodes")
          .listRowSeparator(.hidden)
          .listRowBackground(Color.clear)
      } else if let failure, isRefresh {
        RefreshIssue(message: failure)
          .listRowSeparator(.hidden)
          .listRowBackground(Color.clear)
      }

      if hasEpisodes || show.fetchedAt != nil {
        if scope == .overview {
          ShowEpisodePreview(show: show, order: order, filter: filter, episodeCount: listedCount)
        } else if let list {
          ShowEpisodeSection(show: show, filter: filter, query: search.term, list: list)
        }
      }

      if scope == .overview {
        ShowInformation(show: show, episodeCount: hasEpisodes ? episodeCount : nil)
          .listRowSeparator(.hidden)
          .listRowBackground(Color.clear)
      }
    }
    .listStyle(.plain)
    .listRowInsets(.horizontal, PodvelinStyle.inset)
    .scrollContentBackground(.hidden)
    .podcastListWidth()
    .background(alignment: .top) {
      if scope == .overview {
        // The artwork's color washes the top of the page.
        LinearGradient(
          colors: [
            (ArtworkStore.shared.cachedTint(for: show.artworkURL) ?? artworkTint ?? .clear)
              .opacity(0.55),
            .clear,
          ], startPoint: .top, endPoint: .bottom
        )
        .frame(height: 520)
        .ignoresSafeArea()
        .allowsHitTesting(false)
      }
    }
    .background(Color(uiColor: .systemBackground).ignoresSafeArea())
    .onScrollGeometryChange(for: Bool.self) { geometry in
      geometry.contentOffset.y + geometry.contentInsets.top > 360
    } action: { _, scrolled in
      scrolledPastHeader = scrolled
    }
    .navigationTitle(
      scope == .allEpisodes ? Text("Episodes") : Text(scrolledPastHeader ? show.title : "")
    )
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItemGroup(placement: .topBarTrailing) {
        filterMenu
        sortMenu
        moreMenu
      }
    }
    .confirmationDialog(
      bulkAction?.confirmationTitle ?? Text(verbatim: ""),
      isPresented: Binding(
        get: { bulkAction != nil }, set: { if !$0 { bulkAction = nil } }),
      titleVisibility: .visible, presenting: bulkAction
    ) { action in
      Button(action.title) {
        switch action {
        case .markPlayed, .markUnplayed:
          model.setPlayed(action == .markPlayed, for: show.listedEpisodes)
        case .markFiltered(let played, let filter):
          // All the filter lists, as the episode list fetches them, not just the rows shown.
          model.setPlayed(played, for: show.episodes(in: .newest, filter: filter))
        }
      }
      Button("Cancel", role: .cancel) {}
    } message: { action in
      action.confirmationMessage
    }
    .removeDownloadsConfirmation(for: $removesDownloads)
    .task(id: show.id) { await load() }
    .task(id: search) {
      guard scope == .allEpisodes else { return }
      let list = list ?? EpisodeList(context: model.container.mainContext)
      self.list = list
      let search = search
      await list.find { try search(in: $0) }
    }
    .refreshable { await load(force: true) }
  }

  private var header: some View {
    let wide = sizeClass == .regular && !typeSize.isAccessibilitySize
    let layout =
      wide
      ? AnyLayout(HStackLayout(alignment: .center, spacing: 28))
      : AnyLayout(VStackLayout(spacing: 14))
    return layout {
      PodcastArtwork(url: show.artworkURL, title: show.title, size: 220, corner: 12) {
        artworkTint = $0
      }
      .shadow(color: .black.opacity(0.18), radius: 16, y: 8)
      .padding(.top, 4)

      VStack(alignment: wide ? .leading : .center, spacing: 14) {
        Text(show.title)
          .font(.title2.weight(.bold))
          .multilineTextAlignment(wide ? .leading : .center)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityAddTraits(.isHeader)

        if wide { summary }
        playbackActions
        if !wide { summary }
      }
      .frame(maxWidth: .infinity, alignment: wide ? .leading : .center)
    }
    .padding(.bottom, 12)
  }

  private var playbackActions: some View {
    HStack(spacing: 14) {
      ShowPlaybackButton(show: show, hasEpisodes: hasEpisodes)
      Button {
        model.perform { try model.library.toggleFollow(show) }
      } label: {
        Label(
          show.isFollowed ? "Following" : "Follow",
          systemImage: show.isFollowed ? "checkmark" : "plus"
        )
        .labelStyle(.iconOnly)
        .fontWeight(.semibold)
      }
      .buttonStyle(.bordered)
      .buttonBorderShape(.circle)
      .disabled(!hasEpisodes && !show.isFollowed)
      .accessibilityHint(show.isFollowed ? "Unfollows this show" : "Follows this show")
    }
    .controlSize(.large)
  }

  @ViewBuilder private var summary: some View {
    // The episode the play button plays, introduced by its title.
    if let episode = model.episode(for: .place(.show(show.id))) {
      let title = Text(episode.title).fontWeight(.semibold)
      ExpandableText(
        episode.summary.isEmpty ? title : Text("\(title): \(episode.summary)"),
        lineLimit: 2, isExpanded: $expandsSummary)
    }

    if !show.author.isEmpty {
      Text(show.author)
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private var filterMenu: some View {
    Menu {
      filterPicker.pickerStyle(.inline)
    } label: {
      Label("Filter Episodes", systemImage: filterSymbol)
    }
    .accessibilityValue(Text(filter.title))
    .disabled(!hasEpisodes)
  }

  private var filterSymbol: String {
    filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill"
  }

  private var filterPicker: some View {
    Picker(
      selection: Binding {
        filter
      } set: { filter in
        model.perform { try model.library.setEpisodeFilter(filter, for: show) }
      }
    ) {
      ForEach(EpisodeFilter.allCases) { option in
        Text(option.title).tag(option)
      }
    } label: {
      Label {
        Text("Filter · \(Text(filter.title))")
      } icon: {
        Image(systemName: filterSymbol)
      }
    }
  }

  private var orderMenus: OrderMenus {
    OrderMenus(
      orders: model.library.orders(for: show), allowsManual: false, inlineDisplayOrder: true
    ) { field, order in
      model.editShowOrders(for: show) {
        try model.library.setOrder(order, field: field, for: show)
      }
    }
  }

  private var sortMenu: some View {
    let controls = orderMenus
    return Menu {
      controls
    } label: {
      Label("Sort Episodes", systemImage: "arrow.up.arrow.down")
    }
    .accessibilityValue(controls.orders.display.title)
    .disabled(!hasEpisodes)
  }

  private var moreMenu: some View {
    let sort = orderMenus
    let applePodcastsURL = show.applePodcastsURL
    return Menu {
      ControlGroup {
        FollowShowAction(show: show)
          .disabled(!hasEpisodes && !show.isFollowed)
        ShareShowAction(show: show)
      }

      Divider()

      filterPicker.pickerStyle(.menu)
        .disabled(!hasEpisodes)
      sort.displayPicker("Sort · \(sort.orders.display.title)", systemImage: "arrow.up.arrow.down")
        .pickerStyle(.menu)
        .disabled(!hasEpisodes)

      Divider()

      PlayNextFromShowAction(show: show)

      Divider()

      Button("Settings", systemImage: "gearshape") { sheet.wrappedValue = .showSettings(show) }
      Button(BulkAction.markPlayed.title, systemImage: "checkmark.circle") {
        bulkAction = .markPlayed
      }
      .disabled(!hasEpisodes)
      // Only where they'd differ from the whole show's, and Unplayed lists nothing to unmark.
      if filter != .all {
        filteredAction(played: true)
      }
      Button(BulkAction.markUnplayed.title, systemImage: "minus.circle") {
        bulkAction = .markUnplayed
      }
      .disabled(!hasEpisodes)
      if filter != .all && filter != .unplayed {
        filteredAction(played: false)
      }

      if let applePodcastsURL {
        Button {
          openURL(applePodcastsURL)
        } label: {
          Label("Report a Concern", systemImage: "exclamationmark.bubble")
          Text("Open in Apple Podcasts")
        }
      }

      if !downloads.isEmpty {
        Divider()
        RemoveDownloadsButton(show: show, confirming: $removesDownloads)
      }
    } label: {
      Label("Show Options", systemImage: "ellipsis")
    }
    .menuOrder(.fixed)
  }

  private func filteredAction(played: Bool) -> some View {
    let action = BulkAction.markFiltered(played: played, filter)
    return Button(action.title, systemImage: played ? "checkmark.circle" : "minus.circle") {
      bulkAction = action
    }
    .disabled(show.listedEpisodeCount(matching: filter) == 0)
  }

  /// Loads the show's feed. A refresh you ask for while it loads waits for the same load.
  private func load(force: Bool = false) async {
    guard force || !loading else { return }
    loading = true
    failure = nil
    isRefresh = force
    defer { loading = false }
    do {
      let current = try await model.refresh(show, force: force)
      if current.id != show.id { moved(current) }
    } catch  where !Task.isCancelled {
      failure = error.localizedDescription
    } catch {}
  }
}

/// Offers to remove a show's downloads, in the show's menu and when you touch and hold it in
/// Library. It asks first, with `removeDownloadsConfirmation(for:)`.
struct RemoveDownloadsButton: View {
  let show: Show
  @Binding var confirming: Show?

  var body: some View {
    Button("Remove Downloads", systemImage: "trash", role: .destructive) { confirming = show }
      .tint(.red)
  }
}

private struct FollowShowAction: View {
  @Environment(PodvelinModel.self) private var model
  let show: Show

  var body: some View {
    Button(
      show.isFollowed ? "Unfollow" : "Follow",
      systemImage: show.isFollowed ? "minus.circle" : "plus.circle"
    ) {
      model.perform { try model.library.toggleFollow(show) }
    }
  }
}

private struct ShareShowAction: View {
  let show: Show

  var body: some View {
    if let url = show.applePodcastsURL ?? show.websiteURL {
      ShareLink(item: url, subject: Text(show.title)) {
        Label("Share", systemImage: "square.and.arrow.up")
      }
    }
  }
}

private struct PlayNextFromShowAction: View {
  @Environment(PodvelinModel.self) private var model
  let show: Show

  var body: some View {
    if model.playback.currentEpisode != nil {
      Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
        model.playback.playNext(from: show, in: model.library.orders(for: show).playback)
      }
      .disabled(!model.playback.canPlayNext(from: show))
    }
  }
}

/// The menu of a show you touch and hold, in Library and on Home.
struct ShowActions: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.sheet) private var sheet
  let show: Show
  @Binding var removesDownloads: Show?

  var body: some View {
    FollowShowAction(show: show)
    ShareShowAction(show: show)
    PlayNextFromShowAction(show: show)
    Divider()
    Button("Show Settings", systemImage: "gearshape") { sheet.wrappedValue = .showSettings(show) }
    // Touching and holding a show offers to remove its downloads.
    if model.downloads.hasDownloads(of: show) {
      RemoveDownloadsButton(show: show, confirming: $removesDownloads)
    }
  }
}

extension View {
  /// Asks before removing the show's downloads, and removes them all but one that's playing.
  func removeDownloadsConfirmation(for show: Binding<Show?>) -> some View {
    modifier(RemoveDownloadsConfirmation(show: show))
  }
}

private struct RemoveDownloadsConfirmation: ViewModifier {
  @Environment(PodvelinModel.self) private var model
  @Binding var show: Show?

  func body(content: Content) -> some View {
    content.confirmationDialog(
      "Remove this show’s downloads?",
      isPresented: Binding(get: { show != nil }, set: { if !$0 { show = nil } }),
      titleVisibility: .visible, presenting: show
    ) { show in
      Button("Remove Downloads", role: .destructive) { model.removeDownloads(for: show) }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text("This frees up space on this device. The download of an episode that’s playing is kept.")
    }
  }
}

private struct ShowInformation: View {
  let show: Show
  let episodeCount: Int?

  var body: some View {
    if !show.summary.isEmpty || show.websiteURL != nil || !show.author.isEmpty
      || episodeCount != nil
    {
      VStack(alignment: .leading, spacing: 12) {
        SectionTitle("Information")
        if !show.summary.isEmpty {
          Text(show.summary)
            .foregroundStyle(.secondary)
        }
        if !show.author.isEmpty {
          LabeledContent("Creator", value: show.author)
        }
        if let episodeCount {
          LabeledContent("Episodes", value: episodeCount.formatted())
        }
        if let website = show.websiteURL {
          Link(destination: website) {
            Label("Show Website", systemImage: "safari")
          }
        }
      }
      .font(.subheadline)
      .padding(.vertical, 20)
    }
  }
}

private struct ShowPlaybackButton: View {
  @Environment(PodvelinModel.self) private var model
  let show: Show
  let hasEpisodes: Bool

  var body: some View {
    let place = PlaybackTarget.place(.show(show.id))
    let resumes = model.resumePoint(for: .show(show.id)) != nil
    if resumes || hasEpisodes {
      Button {
        model.playOrPause(place)
      } label: {
        PlaybackActionLabel(
          state: model.playback.controlState(for: place),
          idleTitle: idleTitle(resumes: resumes),
          spinnerTint: PodvelinStyle.onAccent
        )
        .foregroundStyle(PodvelinStyle.onAccent)
        .frame(minWidth: 150)
      }
      .buttonStyle(.borderedProminent)
      .buttonBorderShape(.capsule)
      .accessibilityIdentifier("show-playback")
    }
  }

  /// The play button's title when nothing plays, which names what it starts.
  private func idleTitle(resumes: Bool) -> LocalizedStringKey {
    if resumes { return "Resume" }
    if show.presentedTrailer != nil { return "Trailer" }
    let order = model.library.orders(for: show).playback
    return show.startsWithLatest(in: order) ? "Latest Episode" : "Play"
  }
}

/// Text cut to a few lines that fades out under MORE, and shows in full when tapped. The fade
/// is a mask, so it works over any background.
private struct ExpandableText: View {
  @ScaledMetric(relativeTo: .subheadline) private var fadeWidth = 28.0
  @State private var fullHeight: CGFloat = 0
  @State private var shownHeight: CGFloat = 0
  @State private var moreSize = CGSize.zero
  @Binding var isExpanded: Bool
  let text: Text
  let lineLimit: Int

  init(_ text: Text, lineLimit: Int, isExpanded: Binding<Bool>) {
    self.text = text
    self.lineLimit = lineLimit
    _isExpanded = isExpanded
  }

  var body: some View {
    let truncated = !isExpanded && fullHeight > shownHeight + 1
    Button {
      withAnimation { isExpanded.toggle() }
    } label: {
      text
        .font(.subheadline)
        .lineLimit(isExpanded ? nil : lineLimit)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { shownHeight = $0 }
        .background(alignment: .top) {
          // The whole text, to tell whether the shown lines cut it.
          text
            .font(.subheadline)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hidden()
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { fullHeight = $0 }
        }
        .mask {
          if truncated { fade } else { Rectangle() }
        }
        .overlay(alignment: .bottomTrailing) {
          if truncated {
            Text("MORE")
              .font(.subheadline.weight(.semibold))
              .padding(.leading, 6)
              .onGeometryChange(for: CGSize.self, of: \.size) { moreSize = $0 }
          }
        }
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .allowsHitTesting(truncated || isExpanded)
    .accessibilityHint(
      truncated ? Text("Shows the full description") : isExpanded ? Text("Shows less") : Text(""))
  }

  /// Keeps the text except the end of its last line, which fades out before MORE.
  private var fade: some View {
    VStack(spacing: 0) {
      Rectangle()
      HStack(spacing: 0) {
        Rectangle()
        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
          .frame(width: fadeWidth)
        Color.clear.frame(width: moreSize.width)
      }
      .frame(height: moreSize.height)
    }
  }
}

struct OrderMenus: View {
  let orders: EpisodeOrders
  let allowsManual: Bool
  var inlineDisplayOrder = false
  let update: (EpisodeOrderField, EpisodeOrder) -> Void

  var body: some View {
    if inlineDisplayOrder {
      displayPicker("Display Order").pickerStyle(.inline)
    } else {
      Menu {
        displayPicker("Display Order")
      } label: {
        Label("Display Order", systemImage: "arrow.up.arrow.down")
      }
    }
    Menu {
      orderPicker("Playback Order", for: .playback)
    } label: {
      Label("Playback Order", systemImage: "list.number")
    }
  }

  func displayPicker(_ title: LocalizedStringKey, systemImage: String? = nil) -> some View {
    orderPicker(title, systemImage: systemImage, for: .display)
  }

  private func orderPicker(
    _ title: LocalizedStringKey, systemImage: String? = nil,
    for field: EpisodeOrderField
  ) -> some View {
    Picker(
      selection: Binding(
        get: { orders[keyPath: field.keyPath] },
        set: { update(field, $0) }
      )
    ) {
      ForEach(EpisodeOrder.allCases.filter { allowsManual || $0 != .manual }) { order in
        Text(order.title).tag(order)
      }
    } label: {
      if let systemImage {
        Label(title, systemImage: systemImage)
      } else {
        Text(title)
      }
    }
  }
}
