import SwiftData
import SwiftUI
import UIKit

/// The terms you searched for, the latest first, as the app's defaults keep them.
struct RecentSearches: RawRepresentable, Equatable {
  private static let limit = 10
  private(set) var terms: [String] = []

  init() {}

  init?(rawValue: String) {
    guard let terms = try? JSONDecoder().decode([String].self, from: Data(rawValue.utf8)) else {
      return nil
    }
    self.terms = terms
  }

  var rawValue: String {
    (try? JSONEncoder().encode(terms)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
  }

  /// Puts a term first. One that differs only in case replaces the earlier one.
  mutating func add(_ term: String) {
    terms.removeAll { $0.localizedCaseInsensitiveCompare(term) == .orderedSame }
    terms = Array(([term] + terms).prefix(Self.limit))
  }
}

struct SearchScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.modelContext) private var modelContext
  @Environment(\.horizontalSizeClass) private var sizeClass
  @Binding var path: [PodvelinRoute]
  @Binding var focusSearch: Bool
  @State private var query = ""
  @State private var scope = Scope.all
  @State private var submittedTerm: String?
  @AppStorage("recentSearches") private var recent = RecentSearches()
  @State private var shows: [PodcastShow] = []
  /// The episodes found, without ones a feed refresh removes meanwhile.
  @State private var episodeList: EpisodeList?
  @State private var loading = false
  @State private var showsError: String?
  @State private var episodesError: String?
  @State private var searchRevision = 0
  @FocusState private var searchFocused: Bool
  @State private var keyboardShown = false
  /// Where the results show and where the Shows header pinned at their top is, on screen.
  @State private var resultsFrame = CGRect.zero
  @State private var showsHeaderFrame = CGRect.zero
  /// A result whose failure to follow is brought into view once the keyboard is gone.
  @State private var revealsAfterKeyboard: (show: PodcastShow.ID, layout: FollowFailureLayout)?
  /// About the height of a line of the search field's text, at the selected text size.
  @ScaledMetric(relativeTo: .body) private var searchFieldText = 22.0

  var body: some View {
    let request = SearchRequest(
      term: term, scope: scope, submitted: submittedTerm == term, revision: searchRevision)
    NavigationStack(path: $path) {
      ScrollViewReader { proxy in
        results(proxy)
          .onReceive(
            NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)
          ) { _ in
            guard let (show, layout) = revealsAfterKeyboard else { return }
            revealsAfterKeyboard = nil
            reveal(show, layout, proxy: proxy)
          }
      }
      .navigationTitle("Search")
      .searchable(
        text: $query,
        placement: sizeClass == .regular ? .navigationBarDrawer(displayMode: .always) : .automatic,
        prompt: "Shows and episodes"
      )
      .searchFocused($searchFocused)
      .onChange(of: focusSearch, initial: true) {
        guard focusSearch else { return }
        searchFocused = true
        focusSearch = false
      }
      .searchScopes($scope, activation: .onTextEntry) {
        ForEach(Scope.allCases) { scope in
          Text(scope.title).tag(scope)
        }
      }
      .onSubmit(of: .search) {
        guard !term.isEmpty else { return }
        recent.add(term)
        if submittedTerm == term {
          searchRevision += 1
        } else {
          submittedTerm = term
        }
      }
      .podvelinDestinations()
    }
    .onReceive(
      NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)
    ) { _ in
      keyboardShown = true
    }
    .onReceive(
      NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)
    ) { _ in
      keyboardShown = false
    }
    .onChange(of: path.count) { previous, _ in
      // Results show as you type, so you can open one without submitting the term.
      if previous == 0, !path.isEmpty, !term.isEmpty { recent.add(term) }
    }
    .task(id: request) {
      await search(request)
    }
  }

  private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

  private func results(_ proxy: ScrollViewProxy) -> some View {
    let episodes = episodeList?.episodes() ?? []
    return List {
      if term.isEmpty {
        recentSearches
      } else {
        if loading && shows.isEmpty && episodes.isEmpty {
          ProgressView("Searching")
            .frame(maxWidth: .infinity, minHeight: 100)
            .listRowBackground(Color.clear)
        }
        if let showsError {
          InlineIssue(title: "Show Search Unavailable", detail: showsError) {
            searchRevision += 1
          }
          .listRowBackground(Color.clear)
        }
        if !shows.isEmpty {
          Section {
            ForEach(shows) { show in
              ShowRow(show: show, offersFollow: true) { layout in
                revealFollowFailure(of: show.id, layout, proxy: proxy)
              }
            }
          } header: {
            Text("Shows")
              .onGeometryChange(for: CGRect.self) {
                $0.frame(in: .global)
              } action: {
                showsHeaderFrame = $0
              }
          }
        }
        if !episodes.isEmpty {
          Section("Episodes") {
            ForEach(episodes) { EpisodeCell(episode: $0) }
          }
        }
        if let episodesError {
          InlineIssue(
            title: episodes.isEmpty ? "Episode Search Unavailable" : "Some Episodes Unavailable",
            detail: episodesError
          ) {
            searchRevision += 1
          }
          .listRowBackground(Color.clear)
        }
        if !loading && showsError == nil && episodesError == nil && shows.isEmpty
          && episodes.isEmpty
        {
          ContentUnavailableView.search(text: term)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
      }
    }
    .podcastList()
    // While shows are listed, results don't show through the search field and keyboard or the
    // mini player, so a Follow button in view is never one that Close or the player takes the
    // tap from.
    .scrollEdgeEffectStyle(shows.isEmpty ? .automatic : .hard, for: .bottom)
    .onGeometryChange(for: CGRect.self) {
      $0.frame(in: .global)
    } action: {
      resultsFrame = $0
    }
    .safeAreaPadding(.bottom, searchFieldClearance)
  }

  /// What you searched for before, listed until you type.
  @ViewBuilder private var recentSearches: some View {
    if recent.terms.isEmpty {
      ContentUnavailableView(
        "Search Podcasts", systemImage: "magnifyingglass",
        description: Text("Find shows and episodes to listen to.")
      )
      .listRowSeparator(.hidden)
      .listRowBackground(Color.clear)
    } else {
      Section {
        ForEach(recent.terms, id: \.self) { term in
          Button {
            recent.add(term)
            submittedTerm = term
            query = term
            searchFocused = false
          } label: {
            Label(term, systemImage: "magnifyingglass")
              .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
              .contentShape(.rect)
          }
          .buttonStyle(.plain)
          .listRowBackground(Color.clear)
        }
      } header: {
        HStack {
          Text("Recently Searched")
          Spacer()
          Button("Clear") { recent = RecentSearches() }
            .foregroundStyle(PodvelinStyle.accent)
        }
      }
    }
  }

  /// Room at the end of the results for the search field. Their safe area leaves the field out
  /// above the keyboard, and at accessibility sizes leaves out how much taller it grows, so the
  /// end of the last result, or of one brought into view, would stay behind it.
  private var searchFieldClearance: CGFloat {
    guard sizeClass != .regular else { return 0 }
    // The field is 48 points tall until its text grows, and its edge effect starts 10 points
    // above it. Above the keyboard it sits 8 points over the safe area; otherwise the safe area
    // has room for it, and 7 points more.
    let field = max(48, searchFieldText + 10)
    return keyboardShown ? field + 8 + 10 : max(0, field + 10 - 48 - 7)
  }

  /// The height results show in, under the Shows header and above the search field.
  private var roomForResults: CGFloat {
    // The header is pinned at the top of the results, with as much space under its title as
    // above it.
    var top = resultsFrame.minY
    if !showsHeaderFrame.isEmpty {
      top = showsHeaderFrame.maxY + max(0, showsHeaderFrame.minY - resultsFrame.minY)
    }
    return resultsFrame.maxY - searchFieldClearance - top
  }

  /// Brings Follow and why following failed into view, at the end of the result. When the
  /// keyboard leaves too little room for them, it's put away first, and the search stays as it
  /// was.
  private func revealFollowFailure(
    of show: PodcastShow.ID, _ layout: FollowFailureLayout, proxy: ScrollViewProxy
  ) {
    if keyboardShown && layout.controls > roomForResults {
      revealsAfterKeyboard = (show, layout)
      searchFocused = false
    } else {
      reveal(show, layout, proxy: proxy)
    }
  }

  private func reveal(
    _ show: PodcastShow.ID, _ layout: FollowFailureLayout, proxy: ScrollViewProxy
  ) {
    // Moves the result just into view, or one taller than the room so its end shows.
    withAnimation { proxy.scrollTo(show, anchor: layout.row > roomForResults ? .bottom : nil) }
  }

  /// Searches as you type, after a pause, and right away when you submit. The results on
  /// screen stay until the new term's replace them, so typing doesn't flash the list empty.
  private func search(_ request: SearchRequest) async {
    let term = request.term
    loading = !term.isEmpty
    guard !term.isEmpty else {
      episodeList = nil
      showShows([])
      return
    }
    defer { if !Task.isCancelled { loading = false } }

    if !request.submitted {
      do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
    }
    let catalog = model.catalog
    let library = model.background
    let (outcomes, found) = AsyncStream.makeStream(of: DirectoryOutcome.self)
    async let directory: Void = Self.searchDirectory(request, in: catalog, found: found)
    async let storedShows = request.scope != .episodes ? library.shows(matching: term) : []
    async let storedIDs = request.scope != .shows ? try? library.episodes(titled: term) : []
    let (shown, ids) = await (storedShows, storedIDs ?? [])
    guard !Task.isCancelled else { return }
    let list = episodeList ?? EpisodeList(context: modelContext)
    episodeList = list
    await list.find(ids: ids)
    guard !Task.isCancelled else { return }
    showShows(shown)
    for await outcome in outcomes {
      guard !Task.isCancelled else { return }
      switch outcome {
      case .shows(let result):
        var seen = Set<PodcastShow.ID>()
        shows = (result + shows).filter { seen.insert($0.id).inserted }
      case .episodes(let result):
        await list.find(ids: result + ids)
      case .showsFailed(let message): showsError = message
      case .episodesFailed(let message): episodesError = message
      }
    }
    await directory
  }

  /// Searches the directory, giving what's found as it's found.
  nonisolated private static func searchDirectory(
    _ request: SearchRequest, in catalog: PodcastService,
    found: AsyncStream<DirectoryOutcome>.Continuation
  ) async {
    await withTaskGroup { group in
      if request.scope != .episodes {
        group.addTask {
          do { found.yield(.shows(try await catalog.search(request.term))) } catch {
            found.yield(.showsFailed(error.localizedDescription))
          }
        }
      }
      if request.scope == .episodes || (request.scope == .all && request.submitted) {
        group.addTask {
          do {
            try await catalog.searchEpisodes(request.term) { found.yield(.episodes($0)) }
          } catch {
            found.yield(.episodesFailed(error.localizedDescription))
          }
        }
      }
    }
    found.finish()
  }

  /// Replaces the shows and the results' problems with a new term's.
  private func showShows(_ shows: [PodcastShow]) {
    self.shows = shows
    showsError = nil
    episodesError = nil
  }

  private struct SearchRequest: Equatable {
    let term: String
    let scope: Scope
    let submitted: Bool
    let revision: Int
  }

  private enum Scope: CaseIterable, Identifiable {
    case all, shows, episodes

    var id: Self { self }

    var title: String {
      switch self {
      case .all: String(localized: "All")
      case .shows: String(localized: "Shows")
      case .episodes: String(localized: "Episodes")
      }
    }
  }

  private enum DirectoryOutcome: Sendable {
    case shows([PodcastShow])
    case episodes([String])
    case showsFailed(String)
    case episodesFailed(String)
  }
}
