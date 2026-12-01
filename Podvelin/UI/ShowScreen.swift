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
        ShowPage(show: show, scope: .overview)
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
  let show: Show

  var body: some View {
    ShowPage(show: show, scope: .allEpisodes)
  }
}

private struct ShowPage: View {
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
  let show: Show
  let scope: Scope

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

  private var hasEpisodes: Bool { show.episodes.contains(where: \.isListedInFeed) }

  private var content: some View {
    let orders = model.library.orders(for: show)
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
      }

      if hasEpisodes || show.fetchedAt != nil {
        ShowEpisodeSection(
          show: show, orderedEpisodes: show.episodes(in: orders.display), filter: filter,
          query: query, preview: scope == .overview)
      }

      if scope == .overview {
        ShowInformation(show: show, episodeCount: hasEpisodes ? show.listedEpisodes.count : nil)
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
        sortMenu
        moreMenu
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
          model.playback.setPlayed(action == .markPlayed, for: show.listedEpisodes)
        case .removeDownloads:
          model.removeDownloads(for: show)
        }
      }
      Button("Cancel", role: .cancel) {}
    } message: { action in
      Text(action.confirmationMessage)
    }
    .task(id: show.id) { await load() }
    .refreshable { await load(force: true) }
  }

  private var header: some View {
    let identityLayout =
      dynamicTypeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
      : AnyLayout(HStackLayout(alignment: .center, spacing: 16))

    return VStack(alignment: .leading, spacing: 16) {
      identityLayout {
        PodcastArtwork(url: show.artworkURL, title: show.title, size: 106, corner: 16)
        VStack(alignment: .leading, spacing: 6) {
          Text(show.title).font(.title.weight(.bold))
            .accessibilityAddTraits(.isHeader)
          if !show.author.isEmpty {
            Text(show.author).font(.subheadline).foregroundStyle(.secondary)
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
        ShowPlaybackButton(show: show)
        Button {
          model.perform { try model.library.toggleFollow(show) }
        } label: {
          HStack(spacing: 7) {
            Image(systemName: show.isFollowed ? "checkmark" : "plus")
              .symbolRenderingMode(.monochrome)
              .fontWeight(.semibold)
              .frame(width: followGlyphWidth)
              .accessibilityHidden(true)
            Text(show.isFollowed ? "Following" : "Follow")
          }
          .foregroundStyle(PodvelinStyle.accent)
        }
        .buttonStyle(.bordered)
        .disabled(!hasEpisodes && !show.isFollowed)
        .accessibilityHint(show.isFollowed ? "Unfollows this show" : "Follows this show")
      }
      .controlSize(.large)
      if !show.summary.isEmpty {
        DisclosureGroup("About This Show") {
          Text(show.summary)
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
    .disabled(!hasEpisodes)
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
    let playbackOrder = model.library.orders(for: show).playback
    return Menu {
      ControlGroup {
        Button(
          show.isFollowed ? "Unfollow" : "Follow",
          systemImage: show.isFollowed ? "minus.circle" : "plus.circle"
        ) {
          model.perform { try model.library.toggleFollow(show) }
        }
        .disabled(!hasEpisodes && !show.isFollowed)

        if let url = applePodcastsURL ?? show.websiteURL {
          ShareLink(item: url, subject: Text(show.title)) {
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
        model.playback.playNext(from: show, in: playbackOrder)
      }
      .disabled(model.playback.nextCandidate(in: show, order: playbackOrder) == nil)

      Divider()

      Button("Settings", systemImage: "gearshape") { model.sheet = .showSettings(show) }
      Button(BulkAction.markPlayed.title, systemImage: "checkmark.circle") {
        bulkAction = .markPlayed
      }
      .disabled(!hasEpisodes)
      Button(BulkAction.markUnplayed.title, systemImage: "minus.circle") {
        bulkAction = .markUnplayed
      }
      .disabled(!hasEpisodes)

      if let applePodcastsURL {
        Button {
          openURL(applePodcastsURL)
        } label: {
          Label("Report a Concern", systemImage: "exclamationmark.bubble")
          Text("Open in Apple Podcasts")
        }
      }

      if show.episodes.contains(where: { $0.download != nil }) {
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

  private func load(force: Bool = false) async {
    guard !loading else { return }
    loading = true
    failure = nil
    defer { loading = false }
    do {
      try await model.refresh(show, force: force)
    } catch  where !Task.isCancelled {
      failure = error.localizedDescription
    } catch {}
  }
}

private struct ShowInformation: View {
  let show: Show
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
  let show: Show

  var body: some View {
    let current = model.isShowPlaying(show)
    let point = current ? nil : model.playback.queue.resumePoint(for: .show(show.id))
    let state = current ? model.playback.controlState : .play
    if current || point != nil || show.episodes.contains(where: \.isListedInFeed) {
      Button {
        model.playOrPause(show)
      } label: {
        PlaybackActionLabel(
          state: state,
          idleTitle: current || point != nil ? "Resume" : "Play",
          spinnerTint: PodvelinStyle.onAccent
        )
        .foregroundStyle(PodvelinStyle.onAccent)
      }
      .buttonStyle(.borderedProminent)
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
