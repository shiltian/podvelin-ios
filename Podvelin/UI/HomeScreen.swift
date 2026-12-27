import SwiftData
import SwiftUI

struct HomeScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Query(
    filter: #Predicate<Show> { $0.followedAt != nil }, sort: \Show.followedAt, order: .reverse)
  private var followed: [Show]
  @Query(HomeScreen.historyQuery) private var history: [Episode]
  /// The most episodes a shelf holds. Its page lists them all.
  private static let shelfLimit = 20
  let openSearch: () -> Void

  /// Your listening history, the episodes you listened to most recently first, finished ones
  /// too. Recently Played leaves out those on the Continue Playing shelf, so this has enough to
  /// fill it without them.
  private static var historyQuery: FetchDescriptor<Episode> {
    var history = LibraryQuery.history
    history.fetchLimit = 2 * shelfLimit
    return history
  }

  var body: some View {
    let newEpisodes = model.newEpisodes.episodes(limit: Self.shelfLimit)
    let continuations = model.playback.queue.continuations(limit: Self.shelfLimit)
    let continuing = Set(continuations.map(\.episode.id))
    let recentlyPlayed = Array(
      history.lazy.filter { !continuing.contains($0.id) }.prefix(Self.shelfLimit))
    let needsShows = followed.isEmpty && continuations.isEmpty
    let empty = needsShows && recentlyPlayed.isEmpty
    ScrollView {
      VStack(alignment: .leading, spacing: 22) {
        if let issue = model.refreshIssue {
          RefreshIssue(message: issue)
            .padding(.horizontal, PodvelinStyle.inset)
        }
        if !newEpisodes.isEmpty {
          HomeEpisodeShelf(scope: .newEpisodes, items: newEpisodes) { episode in
            HomeReleaseCard(episode: episode)
          }
        }
        if !continuations.isEmpty {
          HomeEpisodeShelf(scope: .continuePlaying, items: continuations) { continuation in
            HomeCompactCard(
              episode: continuation.episode, target: .continuation(continuation),
              context: continuation.context)
          }
        }
        if needsShows && !empty {
          findPodcasts
            .frame(maxWidth: 420)
            .padding(.horizontal, PodvelinStyle.inset)
        }

        if !followed.isEmpty {
          FollowedShowsShelf(shows: followed)
        }
        if !recentlyPlayed.isEmpty {
          HomeEpisodeShelf(scope: .recentlyPlayed, items: recentlyPlayed) { episode in
            HomeCompactCard(episode: episode)
          }
        }
      }
      .padding(.top, 6)
      .padding(.bottom, 24)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .frame(maxWidth: .infinity)
    .overlay {
      if empty {
        ContentUnavailableView {
          Label("No Shows Yet", systemImage: "waveform")
        } description: {
          Text("Follow a podcast to see new episodes here.")
        } actions: {
          Button("Find Podcasts", systemImage: "magnifyingglass", action: openSearch)
            .foregroundStyle(PodvelinStyle.onAccent)
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
      }
    }
    .background(Color(uiColor: .systemBackground).ignoresSafeArea())
    .navigationTitle("Home")
    .refreshable { await model.refreshFollowedShows(force: true) }
  }

  private var findPodcasts: some View {
    Button(action: openSearch) {
      HStack(spacing: 12) {
        Label("Find Podcasts", systemImage: "magnifyingglass")
          .font(.headline)
        Spacer(minLength: 8)
        Image(systemName: "chevron.forward")
          .font(.footnote.weight(.semibold))
          .accessibilityHidden(true)
      }
      .foregroundStyle(PodvelinStyle.accent)
      .padding(.horizontal, 16)
      .padding(.vertical, 8)
      .frame(minHeight: 52)
      .background(PodvelinStyle.accent.opacity(0.065), in: .rect(cornerRadius: 16))
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
  }
}

private struct FollowedShowsShelf: View {
  @Environment(\.horizontalSizeClass) private var sizeClass
  @State private var removesDownloads: Show?
  let shows: [Show]

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      SectionTitle("Your Shows").padding(.horizontal, PodvelinStyle.inset)
      ScrollView(.horizontal) {
        LazyHStack(alignment: .top, spacing: 14) {
          ForEach(shows) { show in
            ShowTile(show: show, removesDownloads: $removesDownloads)
              .frame(width: sizeClass == .regular ? 176 : 132)
          }
        }
      }
      .contentMargins(.horizontal, PodvelinStyle.inset, for: .scrollContent)
      .scrollIndicators(.hidden)
    }
    .removeDownloadsConfirmation(for: $removesDownloads)
  }
}
