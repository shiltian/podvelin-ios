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
  @State private var addFeed = false
  @State private var searchRevision = 0

  var body: some View {
    let request = SearchRequest(
      term: term, scope: scope, submitted: submittedTerm == term, revision: searchRevision)
    NavigationStack(path: $path) {
      results
        .background(PodvelinStyle.background.ignoresSafeArea())
        .navigationTitle("Search")
        .toolbar {
          ToolbarItem(placement: .topBarTrailing) {
            Button("Open a Podcast Feed", systemImage: "link") { addFeed = true }
          }
        }
        .searchable(
          text: $query, placement: .navigationBarDrawer(displayMode: .always),
          prompt: "Shows and episodes"
        )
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
    .sheet(isPresented: $addFeed) {
      FeedAddressSheet { show in
        path.append(.show(show.metadata))
      }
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
    showResults(
      shows: request.scope != .episodes ? storedShows(matching: term) : [],
      episodes: request.scope != .shows ? storedEpisodes(matching: term) : [])

    await withTaskGroup(of: DirectoryOutcome.self) { group in
      if request.scope != .episodes {
        group.addTask {
          do { return .shows(try await catalog.search(term)) } catch {
            return .showsFailed(error.localizedDescription)
          }
        }
      }
      if request.scope == .episodes || (request.scope == .all && request.submitted) {
        group.addTask {
          do { return .episodes(try await catalog.searchEpisodes(term)) } catch {
            return .episodesFailed(error.localizedDescription)
          }
        }
      }
      while let outcome = await group.next(), !Task.isCancelled {
        switch outcome {
        case .shows(let result):
          var seen = Set<PodcastShow.ID>()
          shows = (result + shows).filter { seen.insert($0.id).inserted }
        case .episodes(let ids): mergeEpisodes(storedEpisodes(ids: ids))
        case .showsFailed(let message): showsError = message
        case .episodesFailed(let message): episodesError = message
        }
      }
    }
  }

  /// Replaces the results and their problems with a new term's.
  private func showResults(shows: [PodcastShow], episodes: [Episode]) {
    self.shows = shows
    self.episodes = episodes
    showsError = nil
    episodesError = nil
  }

  /// Shows already in the library or catalog, followed shows first.
  private func storedShows(matching term: String) -> [PodcastShow] {
    var descriptor = FetchDescriptor<Show>(
      predicate: #Predicate {
        $0.title.localizedStandardContains(term) || $0.author.localizedStandardContains(term)
      },
      sortBy: [
        SortDescriptor(\.followedAt, order: .reverse),
        SortDescriptor(\.lastOpenedAt, order: .reverse),
      ])
    descriptor.fetchLimit = 35
    return ((try? modelContext.fetch(descriptor)) ?? []).filter { !$0.isPlaceholder }
      .map(\.metadata)
  }

  /// Stored episodes whose title matches, most recent first.
  private func storedEpisodes(matching term: String) -> [Episode] {
    var descriptor = FetchDescriptor<Episode>(
      predicate: #Predicate { $0.title.localizedStandardContains(term) },
      sortBy: [SortDescriptor(\.publishedAt, order: .reverse)])
    descriptor.fetchLimit = 24
    return (try? modelContext.fetch(descriptor)) ?? []
  }

  private func storedEpisodes(ids: [String]) -> [Episode] {
    let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { ids.contains($0.id) })
    let found = (try? modelContext.fetch(descriptor)) ?? []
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

private struct FeedAddressSheet: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @State private var address = ""
  @State private var loading = false
  @State private var error: String?
  @State private var request: Task<Void, Never>?
  let open: (Show) -> Void

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("https://example.com/podcast.xml", text: $address)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.go)
            .onSubmit(submit)
            .accessibilityLabel("Podcast feed URL")
        } header: {
          Text("RSS URL")
        } footer: {
          Text("Enter the publisher’s public HTTPS podcast feed.")
        }
        if loading {
          ProgressView("Reading Feed")
        }
        if let error {
          Label(error, systemImage: "exclamationmark.circle")
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle("Open Podcast Feed")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel) { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Open", action: submit)
            .disabled(loading || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
    }
    .onDisappear { request?.cancel() }
  }

  private func submit() {
    guard !loading else { return }
    let entered = address.trimmingCharacters(in: .whitespacesAndNewlines)
    let urlString = entered.contains("://") ? entered : "https://" + entered
    guard let url = PodcastURL.https(urlString, upgradingHTTP: false) else {
      error = String(localized: "Enter a valid public HTTPS feed URL.")
      return
    }
    loading = true
    error = nil
    request = Task {
      defer { loading = false }
      do {
        let show = try await model.openFeed(at: url)
        try Task.checkCancellation()
        dismiss()
        open(show)
      } catch  where !Task.isCancelled {
        self.error = error.localizedDescription
      } catch {}
    }
  }
}
