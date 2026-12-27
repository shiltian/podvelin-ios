import SwiftData
import SwiftUI

enum HomeEpisodeScope: String {
  case newEpisodes = "home-new-episodes"
  case continuePlaying = "home-continue-playing"
  case recentlyPlayed = "home-recently-played"

  var title: LocalizedStringKey {
    switch self {
    case .newEpisodes: "New Episodes"
    case .continuePlaying: "Continue Playing"
    case .recentlyPlayed: "Recently Played"
    }
  }

  /// Its page. Recently Played's is your listening history.
  var route: PodvelinRoute {
    switch self {
    case .newEpisodes: .newEpisodes
    case .continuePlaying: .continuePlaying
    case .recentlyPlayed: .history
    }
  }

  static let spacing: CGFloat = 14

  /// On iPad, divide the visible shelf into whole cards including the gaps between them.
  func cardWidth(available: CGFloat, accessible: Bool) -> CGFloat {
    if accessible { return min(available, 420) }
    if available >= 560 {
      let span = available + Self.spacing
      let columns = (span / (self == .newEpisodes ? 280 : 340)).rounded(.down)
      return min(self == .newEpisodes ? 340 : 420, span / columns - Self.spacing)
    }
    switch self {
    case .newEpisodes: return min(272, available * 0.70)
    case .continuePlaying, .recentlyPlayed: return min(362, available * 0.90)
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
        LazyHStack(alignment: .top, spacing: HomeEpisodeScope.spacing) {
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
  @Environment(\.horizontalSizeClass) private var sizeClass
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
            aspectRatio: dynamicTypeSize.isAccessibilitySize
              ? 1.55 : (sizeClass == .regular ? 1 : 1.25)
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
            let title = Text(episode.title).font(.headline).foregroundStyle(.white)
            if dynamicTypeSize.isAccessibilitySize {
              title.fixedSize(horizontal: false, vertical: true)
            } else {
              title.lineLimit(2, reservesSpace: sizeClass == .regular)
            }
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
    .contentShape(.contextMenuPreview, .rect(cornerRadius: 17))
    .contextMenu { EpisodeActions(episode: episode, target: .episode(episode)) }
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
        .fixedSize(horizontal: false, vertical: true)
      if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
      ReleaseDate(episode.publishedAt)
        .foregroundStyle(.white.opacity(0.75))
        .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
    }
    .font(.caption.weight(.semibold))
  }
}

/// The small card for episodes you've played, in Continue Playing and Recently Played.
struct HomeCompactCard: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  let episode: Episode
  /// What the card's play control plays, when it's more than the episode on its own.
  var target: PlaybackTarget? = nil
  /// The show or playlist the card names, or else the episode's show.
  var context: PlaybackContextID? = nil

  var body: some View {
    let route = PodvelinRoute.episode(episode, target: target)
    let source = model.contextName(context) ?? episode.showTitle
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
                Text(source)
              }
              VStack(alignment: .leading, spacing: 2) {
                ReleaseDate(episode.publishedAt)
                Text(source)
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

        EpisodeRowControls(episode: episode, target: target ?? .episode(episode), style: .shelf)
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
    .background(PodvelinStyle.accent.opacity(0.065), in: .rect(cornerRadius: 15))
    .contentShape(.contextMenuPreview, .rect(cornerRadius: 15))
    .contextMenu { EpisodeActions(episode: episode, target: target) }
    .episodeRowAccessibility(episode, target: target ?? .episode(episode), source: source)
  }
}

struct NewEpisodesScreen: View {
  @Environment(PodvelinModel.self) private var model

  var body: some View {
    let episodes = model.newEpisodes.episodes()
    List {
      if let issue = model.refreshIssue {
        RefreshIssue(message: issue)
          .listRowSeparator(.hidden)
      }
      if episodes.isEmpty {
        ContentUnavailableView("No New Episodes", systemImage: "waveform")
          .listRowSeparator(.hidden)
      }
      ForEach(episodes) { episode in
        EpisodeCell(episode: episode)
      }
    }
    .refreshable { await model.refreshFollowedShows(force: true) }
    .podcastList()
    .navigationTitle(HomeEpisodeScope.newEpisodes.title)
    .navigationBarTitleDisplayMode(.inline)
  }
}

struct ContinuePlayingScreen: View {
  @Environment(PodvelinModel.self) private var model

  var body: some View {
    let continuations = model.playback.queue.continuations
    List {
      if continuations.isEmpty {
        ContentUnavailableView("No Episodes in Progress", systemImage: "play.circle")
          .listRowSeparator(.hidden)
      }
      ForEach(continuations) { continuation in
        EpisodeCell(episode: continuation.episode, target: .continuation(continuation))
          .swipeActions {
            RemoveFromContinuePlayingAction(episode: continuation.episode, swipe: true)
              .tint(.red)
          }
      }
    }
    .podcastList()
    .navigationTitle(HomeEpisodeScope.continuePlaying.title)
    .navigationBarTitleDisplayMode(.inline)
  }
}
