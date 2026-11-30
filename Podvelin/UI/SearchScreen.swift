import SwiftUI

struct SearchScreen: View {
  @Environment(PodvelinModel.self) private var model
  @State private var path: [PodvelinRoute] = []
  @State private var query = ""
  @State private var scope = Scope.all
  @State private var submittedTerm: String?
  @State private var shows: [PodcastShow] = []
  @State private var episodes: [PodcastEpisode] = []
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
        path.append(.show(show))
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
            ForEach(episodes) { EpisodeRow(episode: $0) }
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

  private func search(_ request: SearchRequest) async {
    let term = request.term
    shows = []
    episodes = []
    showsError = nil
    episodesError = nil
    loading = !term.isEmpty
    guard !term.isEmpty else { return }
    defer { if !Task.isCancelled { loading = false } }

    if !request.submitted {
      do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
    }
    let catalog = model.catalog
    if request.scope != .episodes {
      let cached = await catalog.searchCachedShows(term, followed: model.library.followedShows)
      guard !Task.isCancelled else { return }
      shows = cached
    }
    if request.scope != .shows {
      let cached = await model.searchCachedEpisodes(term)
      guard !Task.isCancelled else { return }
      let local = model.library.savedEpisodes + model.downloads.all.map(\.episode)
      mergeEpisodes(
        local.filter {
          $0.title.localizedStandardContains(term) || $0.showTitle.localizedStandardContains(term)
        } + cached)
    }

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
          do { return .episodes(try await model.searchEpisodes(term)) } catch {
            return .episodesFailed(error.localizedDescription)
          }
        }
      }
      while let outcome = await group.next(), !Task.isCancelled {
        switch outcome {
        case .shows(let result):
          var seen = Set<PodcastShow.ID>()
          shows = (result + shows).filter { seen.insert($0.id).inserted }
        case .episodes(let result): mergeEpisodes(result)
        case .showsFailed(let message): showsError = message
        case .episodesFailed(let message): episodesError = message
        }
      }
    }
  }

  private func mergeEpisodes(_ results: [PodcastEpisode]) {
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
    case episodes([PodcastEpisode])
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
  let open: (PodcastShow) -> Void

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
    guard let url = URL(string: urlString), url.scheme?.lowercased() == "https", url.host != nil,
      url.user == nil, url.password == nil
    else {
      error = String(localized: "Enter a valid public HTTPS feed URL.")
      return
    }
    loading = true
    error = nil
    request = Task {
      defer { loading = false }
      do {
        let feed = try await model.feed(at: url)
        try Task.checkCancellation()
        dismiss()
        open(feed.show)
      } catch  where !Task.isCancelled {
        self.error = error.localizedDescription
      } catch {}
    }
  }
}
