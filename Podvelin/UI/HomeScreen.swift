import SwiftUI

struct HomeScreen: View {
  @Environment(PodvelinModel.self) private var model
  let openSearch: () -> Void

  var body: some View {
    let followed = model.library.followedShows
    let newEpisodes = model.newEpisodes
    let continuations = model.playback.continuations
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        Text("Home")
          .font(.largeTitle.weight(.bold))
          .accessibilityAddTraits(.isHeader)
          .padding(.horizontal, PodvelinStyle.inset)

        VStack(alignment: .leading, spacing: 22) {
          if !newEpisodes.isEmpty {
            HomeEpisodeShelf(scope: .newEpisodes, items: newEpisodes) { episode in
              HomeReleaseCard(episode: episode)
            }
          }
          if !continuations.isEmpty {
            HomeEpisodeShelf(scope: .continuePlaying, items: continuations) { continuation in
              HomeContinuationCard(continuation: continuation)
            }
          }
          if followed.isEmpty && continuations.isEmpty {
            findPodcasts
              .padding(.horizontal, PodvelinStyle.inset)
          }

          if !followed.isEmpty {
            FollowedShowsShelf(shows: followed)
          }
        }
      }
      .padding(.top, 6)
      .padding(.bottom, 24)
    }
    .background(Color(uiColor: .systemBackground).ignoresSafeArea())
    .navigationTitle("Home")
    .toolbarVisibility(.hidden, for: .navigationBar)
    .refreshable { await model.loadNewEpisodes(refresh: true) }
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
      .background(PodvelinStyle.surface, in: .rect(cornerRadius: 16))
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
  }
}

private struct FollowedShowsShelf: View {
  let shows: [PodcastShow]

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      SectionTitle("Your Shows").padding(.horizontal, PodvelinStyle.inset)
      ScrollView(.horizontal) {
        LazyHStack(alignment: .top, spacing: 14) {
          ForEach(shows) { show in
            NavigationLink(value: PodvelinRoute.show(show)) {
              VStack(alignment: .leading, spacing: 5) {
                ShowArtwork(show: show, size: 132, corner: 14)
                Text(show.title)
                  .font(.subheadline.weight(.semibold))
                  .lineLimit(2)
                  .fixedSize(horizontal: false, vertical: true)
                if !show.author.isEmpty {
                  Text(show.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
              }
              .frame(width: 132, alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
          }
        }
        .padding(.horizontal, PodvelinStyle.inset)
      }
      .scrollIndicators(.hidden)
    }
  }
}
