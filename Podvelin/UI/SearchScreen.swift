import SwiftData
import SwiftUI

struct SearchScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.modelContext) private var modelContext
  @Binding var path: [PodvelinRoute]
  @State private var query = ""
  @State private var scope = Scope.all
  @State private var submittedTerm: String?
  @State private var shows: [PodcastShow] = []
  @State private var episodes: [Episode] = []
  @State private var loading = false
  @State private var showsError: String?
  @State private var episodesError: String?
  @State private var searchRevision = 0

  var body: some View {
    let request = SearchRequest(
      term: term, scope: scope, submitted: submittedTerm == term, revision: searchRevision)
    NavigationStack(path: $path) {
      results
        .background(PodvelinStyle.background.ignoresSafeArea())
        .navigationTitle("Search")
        // The tabs start searching when this tab is selected, which puts the field at the
        // bottom, as on Apple Podcasts.
        .searchable(text: $query, prompt: "Shows and episodes")
        .searchScopes($scope, activation: .onTextEntry) {
          ForEach(Scope.allCases) { scope in
            Text(scope.title).tag(scope)
          }
        }
        .onSubmit(of: .search) {
          guard !term.isEmpty else { return }
          if submittedTerm == term {
            searchRevision += 1
          } else {
            submittedTerm = term
          }
        }
        .podvelinDestinations()
    }
    .task(id: request) {
      await search(request)
    }
  }

  private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

  private var results: some View {
    List {
      if !term.isEmpty {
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
          Section("Shows") {
            ForEach(shows) { ShowRow(show: $0) }
          }
        }
        if !episodes.isEmpty {
          Section("Episodes") {
            ForEach(episodes) { EpisodeCell(episode: $0) }
          }
        }
        if let episodesError {
          InlineIssue(title: "Episode Search Unavailable", detail: episodesError) {
            searchRevision += 1
          }
          .listRowBackground(Color.clear)
        }
        if !loading && showsError == nil && episodesError == nil && shows.isEmpty
          && episodes.isEmpty
        {
          ContentUnavailableView.search(text: term)
            .listRowBackground(Color.clear)
        }
      }
    }
    .listStyle(.plain)
    .scrollContentBackground(.hidden)
  }

  /// Searches as you type, after a pause, and right away when you submit. The results on
  /// screen stay until the new term's replace them, so typing doesn't flash the list empty.
  private func search(_ request: SearchRequest) async {
    let term = request.term
    loading = !term.isEmpty
    guard !term.isEmpty else {
      showResults(shows: [], episodes: [])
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
    showResults(shows: shown, episodes: storedEpisodes(ids: ids))
    for await outcome in outcomes {
      guard !Task.isCancelled else { return }
      switch outcome {
      case .shows(let result):
        var seen = Set<PodcastShow.ID>()
        shows = (result + shows).filter { seen.insert($0.id).inserted }
      case .episodes(let ids): mergeEpisodes(storedEpisodes(ids: ids))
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

  /// Replaces the results and their problems with a new term's.
  private func showResults(shows: [PodcastShow], episodes: [Episode]) {
    self.shows = shows
    self.episodes = episodes
    showsError = nil
    episodesError = nil
  }

  private func storedEpisodes(ids: [String]) -> [Episode] {
    let found = (try? modelContext.fetch(Episode.withIDs(ids))) ?? []
    let byID = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    return ids.compactMap { byID[$0] }
  }

  private func mergeEpisodes(_ results: [Episode]) {
    var merged = episodes
    var positions = Dictionary(uniqueKeysWithValues: merged.enumerated().map { ($1.id, $0) })
    for episode in results {
      if let index = positions[episode.id] {
        merged[index] = episode
      } else {
        positions[episode.id] = merged.count
        merged.append(episode)
      }
    }
    episodes = merged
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
