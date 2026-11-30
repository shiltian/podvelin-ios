import SwiftUI

struct ShowScreen: View {
  enum Scope {
    case overview, allEpisodes
  }

  private enum BulkAction {
    case markPlayed, markUnplayed, removeDownloads

    var title: LocalizedStringKey {
      switch self {
      case .markPlayed: "Mark All Played"
      case .markUnplayed: "Mark All Unplayed"
      case .removeDownloads: "Remove Downloads"
      }
    }

    var confirmationTitle: LocalizedStringKey {
      switch self {
      case .markPlayed: "Mark all episodes as played?"
      case .markUnplayed: "Mark all episodes as unplayed?"
      case .removeDownloads: "Remove this show’s downloads?"
      }
    }

    var confirmationMessage: LocalizedStringKey {
      switch self {
      case .markPlayed, .markUnplayed: "This applies to every episode in the show’s feed."
      case .removeDownloads: "This frees up space on this device. Any download in use is kept."
      }
    }
  }

  @Environment(PodvelinModel.self) private var model
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.openURL) private var openURL
  @ScaledMetric(relativeTo: .body) private var followGlyphWidth = 16.0
  let show: PodcastShow
  var scope: Scope = .overview

  @State private var feed: PodcastFeed?
  @State private var orderedEpisodes: [PodcastEpisode] = []
  @State private var failure: String?
  @State private var loading = false
  @State private var filter = ShowEpisodeFilter.all
  @State private var query = ""
  @State private var bulkAction: BulkAction?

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

  private var content: some View {
    let display = feed?.show ?? show
    return List {
      if scope == .overview {
        header(display)
          .listRowSeparator(.hidden)
          .listRowBackground(Color.clear)
      }

      if let failure {
        InlineIssue(title: "Feed Unavailable", detail: failure) {
          Task { await load(refresh: true) }
        }
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
      } else if loading && feed == nil {
        ProgressView("Loading Episodes")
          .listRowSeparator(.hidden)
          .listRowBackground(Color.clear)
      }

      if let feed {
        ShowEpisodeSection(
          feed: feed, orderedEpisodes: orderedEpisodes, filter: filter, query: query,
          preview: scope == .overview)
      }

      if scope == .overview {
        ShowInformation(show: display, episodeCount: feed?.episodes.count)
          .listRowSeparator(.hidden)
          .listRowBackground(Color.clear)
      }
    }
    .listStyle(.plain)
    .listRowInsets(.horizontal, PodvelinStyle.inset)
    .scrollContentBackground(.hidden)
    .background(PodvelinStyle.background.ignoresSafeArea())
    .navigationTitle(scope == .overview ? Text("Show") : Text("Episodes"))
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItemGroup(placement: .topBarTrailing) {
        filterMenu
        sortMenu(for: display)
        moreMenu(for: display)
      }
    }
    .confirmationDialog(
      bulkAction?.confirmationTitle ?? "",
      isPresented: Binding(
        get: { bulkAction != nil }, set: { if !$0 { bulkAction = nil } }),
      titleVisibility: .visible, presenting: bulkAction
    ) { action in
      Button(action.title, role: action == .removeDownloads ? .destructive : nil) {
        switch action {
        case .markPlayed, .markUnplayed:
          if let feed { model.playback.setPlayed(action == .markPlayed, for: feed.episodes) }
        case .removeDownloads:
          model.removeDownloads(for: display)
        }
      }
      Button("Cancel", role: .cancel) {}
    } message: { action in
      Text(action.confirmationMessage)
    }
    .onChange(of: model.library.orders(for: display).display) { _, order in
      orderedEpisodes = feed?.episodes(in: order) ?? []
    }
    .task(id: show.id) { await load() }
    .refreshable { await load(refresh: true) }
  }

  private func header(_ display: PodcastShow) -> some View {
    let following = model.library.isFollowing(display)
    let identityLayout =
      dynamicTypeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
      : AnyLayout(HStackLayout(alignment: .center, spacing: 16))

    return VStack(alignment: .leading, spacing: 16) {
      identityLayout {
        ShowArtwork(show: display, size: 106, corner: 16)
        VStack(alignment: .leading, spacing: 6) {
          Text(display.title).font(.title.weight(.bold))
            .accessibilityAddTraits(.isHeader)
          if !display.author.isEmpty {
            Text(display.author).font(.subheadline).foregroundStyle(.secondary)
          }
        }
        .fixedSize(horizontal: false, vertical: true)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      let actionLayout =
        dynamicTypeSize.isAccessibilitySize
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
        : AnyLayout(HStackLayout(spacing: 10))
      actionLayout {
        ShowPlaybackButton(show: display, feed: feed)
        Button {
          model.editLibrary { try await model.library.toggleFollow(display) }
        } label: {
          HStack(spacing: 7) {
            Image(systemName: following ? "checkmark" : "plus")
              .symbolRenderingMode(.monochrome)
              .fontWeight(.semibold)
              .frame(width: followGlyphWidth)
              .accessibilityHidden(true)
            Text(following ? "Following" : "Follow")
          }
          .foregroundStyle(PodvelinStyle.accent)
        }
        .buttonStyle(.bordered)
        .disabled(feed == nil && !following)
        .accessibilityHint(following ? "Unfollows this show" : "Follows this show")
      }
      .controlSize(.large)
      if !display.summary.isEmpty {
        DisclosureGroup("About This Show") {
          Text(display.summary)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
            .textSelection(.enabled)
        }
        .font(.subheadline)
      }
    }
    .padding(16)
    .background(PodvelinStyle.surface, in: .rect(cornerRadius: 20))
    .padding(.vertical, 12)
  }

  private var filterMenu: some View {
    Menu {
      filterPicker.pickerStyle(.inline)
    } label: {
      Label("Filter Episodes", systemImage: filterSymbol)
    }
    .accessibilityValue(Text(filter.title))
    .disabled(feed?.episodes.isEmpty != false)
  }

  private var filterSymbol: String {
    filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill"
  }

  private var filterPicker: some View {
    Picker(selection: $filter) {
      ForEach(ShowEpisodeFilter.allCases) { option in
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

  private func orderMenus(for display: PodcastShow) -> OrderMenus {
    OrderMenus(
      orders: model.library.orders(for: display), allowsManual: false, inlineDisplayOrder: true
    ) { field, order in
      model.editShowOrders(for: display, feed: feed) {
        try await model.library.setOrder(order, field: field, for: display)
      }
    }
  }

  private func sortMenu(for display: PodcastShow) -> some View {
    let controls = orderMenus(for: display)
    return Menu {
      controls
    } label: {
      Label("Sort Episodes", systemImage: "arrow.up.arrow.down")
    }
    .accessibilityValue(controls.orders.display.title)
    .disabled(feed?.episodes.isEmpty != false)
  }

  private func moreMenu(for display: PodcastShow) -> some View {
    let following = model.library.isFollowing(display)
    let applePodcastsURL = display.applePodcastsURL ?? show.applePodcastsURL
    let hasEpisodes = feed?.episodes.isEmpty == false
    let canMarkEpisodes = model.playbackRestored && hasEpisodes
    let sort = orderMenus(for: display)
    return Menu {
      ControlGroup {
        Button(
          following ? "Unfollow" : "Follow", systemImage: following ? "minus.circle" : "plus.circle"
        ) {
          model.editLibrary { try await model.library.toggleFollow(display) }
        }
        .disabled(feed == nil && !following)

        if let url = applePodcastsURL ?? display.websiteURL {
          ShareLink(item: url, subject: Text(display.title)) {
            Label("Share", systemImage: "square.and.arrow.up")
          }
        }
      }

      Divider()

      filterPicker.pickerStyle(.menu)
        .disabled(!hasEpisodes)
      sort.displayPicker("Sort · \(sort.orders.display.title)", systemImage: "arrow.up.arrow.down")
        .pickerStyle(.menu)
        .disabled(!hasEpisodes)

      Divider()

      Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
        if let feed {
          model.playback.playNext(from: feed, in: model.library.orders(for: display).playback)
        }
      }
      .disabled(!model.playbackRestored || feed.map(model.playback.canPlayNext) != true)

      Divider()

      Button("Settings", systemImage: "gearshape") { model.sheet = .showSettings(display) }
      Button(BulkAction.markPlayed.title, systemImage: "checkmark.circle") {
        bulkAction = .markPlayed
      }
      .disabled(!canMarkEpisodes)
      Button(BulkAction.markUnplayed.title, systemImage: "minus.circle") {
        bulkAction = .markUnplayed
      }
      .disabled(!canMarkEpisodes)

      if let applePodcastsURL {
        Button {
          openURL(applePodcastsURL)
        } label: {
          Label("Report a Concern", systemImage: "exclamationmark.bubble")
          Text("Open in Apple Podcasts")
        }
      }

      if model.downloads.hasDownloads(for: display.id) {
        Divider()
        Button(BulkAction.removeDownloads.title, systemImage: "trash", role: .destructive) {
          bulkAction = .removeDownloads
        }
        .tint(.red)
      }
    } label: {
      Label("Show Options", systemImage: "ellipsis")
    }
    .menuOrder(.fixed)
  }

  private func load(refresh: Bool = false) async {
    guard !loading else { return }
    loading = true
    failure = nil
    defer { loading = false }
    do {
      if feed == nil, let cached = await model.cachedFeed(for: show) {
        try Task.checkCancellation()
        model.rememberArtwork(from: cached.show, openedFrom: show)
        displayFeed(cached)
      }
      let found = try await model.feed(for: show, refresh: refresh)
      try Task.checkCancellation()
      model.rememberArtwork(from: found.show, openedFrom: show)
      displayFeed(found)
      model.playback.updateContinuation(
        for: .show(found.show.id), entries: model.playbackEntries(for: found))
      await model.receiveShowFeed(found)
    } catch  where !Task.isCancelled {
      failure = error.localizedDescription
    } catch {}
  }

  private func displayFeed(_ value: PodcastFeed) {
    guard feed != value else { return }
    orderedEpisodes = value.episodes(in: model.library.orders(for: value.show).display)
    feed = value
  }
}

private struct ShowInformation: View {
  let show: PodcastShow
  let episodeCount: Int?

  var body: some View {
    if show.websiteURL != nil || !show.author.isEmpty || episodeCount != nil {
      VStack(alignment: .leading, spacing: 16) {
        if let website = show.websiteURL {
          Link(destination: website) {
            Label("Show Website", systemImage: "safari")
              .frame(maxWidth: .infinity, minHeight: 32)
          }
          .buttonStyle(.bordered)
        }
        if !show.author.isEmpty || episodeCount != nil {
          SectionTitle("Information")

          if !show.author.isEmpty {
            LabeledContent("Creator", value: show.author)
          }
          if let episodeCount {
            LabeledContent("Episodes", value: episodeCount.formatted())
          }
        }
      }
      .padding(16)
      .background(PodvelinStyle.surface, in: .rect(cornerRadius: 16))
      .padding(.vertical, 12)
    }
  }
}

private struct ShowPlaybackButton: View {
  @Environment(PodvelinModel.self) private var model
  let show: PodcastShow
  let feed: PodcastFeed?

  var body: some View {
    let context = PlaybackContextID.show(show.id)
    let current = model.playback.context == context
    let point = current ? nil : model.playback.resumePoint(for: context)
    let state = current ? model.playback.controlState : .play
    if current || point != nil || feed?.episodes.isEmpty == false {
      Button {
        if model.playback.context == context {
          model.playback.togglePlayback()
        } else if let feed {
          let entries = model.playbackEntries(for: feed)
          if point != nil {
            model.playback.resume(context: context, entries: entries)
          } else if let first = entries.first {
            model.playback.play(context: context, entries: entries, startingAt: first.id)
          }
        } else if point != nil {
          Task { await model.resume(context) }
        }
      } label: {
        PlaybackActionLabel(
          state: state,
          idleTitle: current || point != nil ? "Resume" : "Play",
          spinnerTint: PodvelinStyle.onAccent
        )
        .foregroundStyle(PodvelinStyle.onAccent)
      }
      .buttonStyle(.borderedProminent)
      .disabled(!model.playbackRestored)
      .accessibilityIdentifier("show-playback")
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
