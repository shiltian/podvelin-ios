import SwiftData
import SwiftUI

enum HomeEpisodeScope: String {
  case newEpisodes = "home-new-episodes"
  case continuePlaying = "home-continue-playing"

  var title: LocalizedStringKey {
    switch self {
    case .newEpisodes: "New Episodes"
    case .continuePlaying: "Continue Playing"
    }
  }

  var route: PodvelinRoute {
    switch self {
    case .newEpisodes: .newEpisodes
    case .continuePlaying: .continuePlaying
    }
  }

  /// Each followed show's latest episode, released in the last 30 days, until you play or
  /// start it, newest first. An episode you've started is in Continue Playing instead, and a
  /// show whose latest episode you've played has none here, even with older ones unplayed.
  static func newEpisodes(limit: Int? = nil, now: Date = .now) -> FetchDescriptor<Episode> {
    let cutoff = now.addingTimeInterval(-30 * 86_400)
    // The release date is compared as it's stored, after it's known to be there, so the store
    // reads the episodes of those 30 days through its index rather than every one.
    let released = #Predicate<Episode> { episode in
      episode.publishedAt != nil && episode.publishedAt! >= cutoff && episode.publishedAt! <= now
    }
    let unplayed = #Predicate<Episode> { episode in
      episode.show?.followedAt != nil && episode.isListedInFeed && episode.playedAt == nil
        && episode.progress == 0
    }
    // A later episode of the same show is looked for through the show's index.
    let latest = #Predicate<Episode> { episode in
      !episode.show!.episodes.contains { (later: Episode) -> Bool in
        later.isListedInFeed && later.publishedAt != nil
          && later.publishedAt! > episode.publishedAt! && later.publishedAt! <= now
      }
    }
    var descriptor = FetchDescriptor<Episode>(
      predicate: #Predicate {
        released.evaluate($0) && unplayed.evaluate($0) && latest.evaluate($0)
      },
      sortBy: [SortDescriptor(\.publishedAt, order: .reverse)])
    descriptor.fetchLimit = limit
    return descriptor
  }

  func cardWidth(available: CGFloat, accessible: Bool) -> CGFloat {
    if accessible { return min(available, 420) }
    switch self {
    case .newEpisodes: return min(272, available * 0.70)
    case .continuePlaying: return min(362, available * 0.90)
    }
  }
}

struct HomeEpisodeShelf<Item: Identifiable, Card: View>: View {
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  let scope: HomeEpisodeScope
  let items: [Item]
  let card: (Item) -> Card

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      NavigationLink(value: scope.route) {
        HStack(spacing: 8) {
          SectionTitle(scope.title)
          Image(systemName: "chevron.forward")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(PodvelinStyle.accent)
            .accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityIdentifier(scope.rawValue)
      .padding(.horizontal, PodvelinStyle.inset)

      ScrollView(.horizontal) {
        LazyHStack(alignment: .top, spacing: 14) {
          ForEach(items) { item in
            card(item)
              .containerRelativeFrame(.horizontal, alignment: .topLeading) { available, _ in
                scope.cardWidth(
                  available: available, accessible: dynamicTypeSize.isAccessibilitySize)
              }
          }
        }
        .scrollTargetLayout()
      }
      .contentMargins(.horizontal, PodvelinStyle.inset, for: .scrollContent)
      .scrollIndicators(.hidden)
      .scrollTargetBehavior(.viewAligned)
      .accessibilityIdentifier(scope.rawValue + "-shelf")
    }
  }
}

struct HomeReleaseCard: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @State private var artworkTint: Color?
  let episode: Episode

  var body: some View {
    let tint =
      ArtworkStore.shared.cachedTint(for: episode.effectiveArtworkURL) ?? artworkTint
      ?? PodcastArtwork.placeholderColor(for: episode.showTitle)
    let surface = tint.mix(with: PlayerBackdrop.base, by: 0.57)
    VStack(alignment: .leading, spacing: 2) {
      NavigationLink(value: PodvelinRoute.episode(episode)) {
        VStack(alignment: .leading, spacing: 4) {
          PodcastArtwork(
            url: episode.effectiveArtworkURL, title: episode.showTitle, corner: 0,
            aspectRatio: dynamicTypeSize.isAccessibilitySize ? 1.55 : 1.25
          ) { artworkTint = $0 }
          .overlay(alignment: .bottom) {
            LinearGradient(
              colors: [.clear, surface], startPoint: .top, endPoint: .bottom
            )
            .frame(height: 38)
            .allowsHitTesting(false)
          }

          VStack(alignment: .leading, spacing: 4) {
            metadata
            Text(episode.title)
              .font(.headline)
              .foregroundStyle(.white)
              .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            if !episode.summary.isEmpty {
              Text(episode.summary)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.77))
                .lineLimit(2)
            }
          }
          .multilineTextAlignment(.leading)
          .padding(.horizontal, 14)
        }
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityElement(children: .combine)

      EpisodeRowControls(episode: episode, target: .episode(episode), style: .onDarkShelf)
        .padding(.horizontal, 14)
        .padding(.bottom, 7)
    }
    .background(surface, in: .rect(cornerRadius: 17))
    .clipShape(.rect(cornerRadius: 17))
    .episodeRowAccessibility(episode, target: .episode(episode), source: episode.showTitle)
  }

  private var metadata: some View {
    let layout =
      dynamicTypeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
      : AnyLayout(HStackLayout(spacing: 8))
    return layout {
      Text(episode.showTitle)
        .foregroundStyle(PodvelinStyle.mint)
        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
      if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
      ReleaseDate(episode.publishedAt)
        .foregroundStyle(.white.opacity(0.75))
        .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
    }
    .font(.caption.weight(.semibold))
  }
}

struct HomeContinuationCard: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  let continuation: PlaybackContinuation

  var body: some View {
    let episode = continuation.episode
    let route = PodvelinRoute.episode(episode, target: .continuation(continuation))
    let layout =
      dynamicTypeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
      : AnyLayout(HStackLayout(alignment: .top, spacing: 11))
    layout {
      NavigationLink(value: route) {
        PodcastArtwork(
          url: episode.effectiveArtworkURL, title: episode.showTitle, size: 76, corner: 9)
      }
      .buttonStyle(.plain)
      .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 1) {
        NavigationLink(value: route) {
          VStack(alignment: .leading, spacing: 3) {
            ViewThatFits(in: .horizontal) {
              HStack(spacing: 6) {
                ReleaseDate(episode.publishedAt)
                Text(model.contextName(continuation.context) ?? episode.showTitle)
              }
              VStack(alignment: .leading, spacing: 2) {
                ReleaseDate(episode.publishedAt)
                Text(model.contextName(continuation.context) ?? episode.showTitle)
              }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            Text(episode.title)
              .font(.subheadline.weight(.semibold))
              .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .multilineTextAlignment(.leading)
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)

        EpisodeRowControls(
          episode: episode, target: .continuation(continuation), style: .shelf)
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
    .background(PodvelinStyle.accent.opacity(0.065), in: .rect(cornerRadius: 15))
    .episodeRowAccessibility(
      episode, target: .continuation(continuation),
      source: model.contextName(continuation.context) ?? episode.showTitle)
  }
}

struct HomeEpisodeCollection: View {
  @Environment(PodvelinModel.self) private var model
  @Query(HomeEpisodeScope.newEpisodes()) private var newEpisodes: [Episode]
  let scope: HomeEpisodeScope

  var body: some View {
    Group {
      switch scope {
      case .newEpisodes:
        List {
          let episodes = newEpisodes
          if episodes.isEmpty {
            ContentUnavailableView("No New Episodes", systemImage: "waveform")
          }
          ForEach(episodes) { episode in
            EpisodeCell(episode: episode)
          }
        }
        .refreshable { await model.refreshFollowedShows(force: true) }
      case .continuePlaying:
        List {
          let continuations = model.playback.queue.continuations
          if continuations.isEmpty {
            ContentUnavailableView("No Episodes in Progress", systemImage: "play.circle")
          }
          ForEach(continuations) { continuation in
            EpisodeCell(episode: continuation.episode, target: .continuation(continuation))
          }
        }
      }
    }
    .listStyle(.plain)
    .navigationTitle(scope.title)
    .navigationBarTitleDisplayMode(.inline)
  }
}
