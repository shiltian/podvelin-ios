import SwiftData
import SwiftUI

extension EpisodeFilter {
  var title: LocalizedStringResource {
    switch self {
    case .all: "All Episodes"
    case .unplayed: "Unplayed"
    case .saved: "Saved"
    case .downloaded: "Downloaded"
    }
  }

  /// What a show's list says when the filter keeps none of its episodes.
  var emptyTitle: LocalizedStringResource {
    switch self {
    case .all: "No Episodes"
    case .unplayed: "No Unplayed Episodes"
    case .saved: "No Saved Episodes"
    case .downloaded: "No Downloaded Episodes"
    }
  }
}

/// The first few of a show's episodes. The filter applies in the store, so only the rows shown
/// are fetched.
struct ShowEpisodePreview: View {
  private static let count = 8

  let show: Show
  let filter: EpisodeFilter
  /// Every episode the show lists that passes the filter, for See All.
  let episodeCount: Int
  private let listing: EpisodeListing
  @Query private var dated: [Episode]
  @Query private var undated: [Episode]

  init(show: Show, order: EpisodeOrder, filter: EpisodeFilter, episodeCount: Int) {
    self.show = show
    self.filter = filter
    self.episodeCount = episodeCount
    let listing = EpisodeListing(
      showID: show.id, order: order, filter: filter, inSequence: show.isSerial)
    self.listing = listing
    var dated = listing.dated
    var undated = listing.undated
    dated.fetchLimit = listing.fetchLimit(for: Self.count)
    undated.fetchLimit = listing.fetchLimit(for: Self.count)
    _dated = Query(dated)
    _undated = Query(undated)
  }

  var body: some View {
    let episodes = listing.arrange(dated: dated, undated: undated).prefix(Self.count)
    let destination = PodvelinRoute.showEpisodes(show)

    Section {
      NavigationLink(value: destination) {
        HStack(spacing: 8) {
          SectionTitle("Episodes")
          Image(systemName: "chevron.forward")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(PodvelinStyle.accent)
            .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(.rect)
      }
      .navigationLinkIndicatorVisibility(.hidden)
      .accessibilityIdentifier("show-episodes-heading")

      if episodes.isEmpty { NoShowEpisodes(filter: filter) }

      ForEach(episodes) { ShowEpisodeRow(episode: $0, show: show) }

      if episodeCount > episodes.count {
        NavigationLink(value: destination) {
          Text("See All (\(episodeCount.formatted()))")
            .foregroundStyle(PodvelinStyle.accent)
            .frame(minHeight: 44, alignment: .leading)
        }
        .accessibilityIdentifier("show-see-all")
      }
    }
    .listRowBackground(Color.clear)
  }
}

/// Every episode of a show that a list found.
struct ShowEpisodeSection: View {
  let show: Show
  let filter: EpisodeFilter
  let query: String
  let list: EpisodeList

  var body: some View {
    Section {
      if let identifiers = list.identifiers {
        if identifiers.isEmpty {
          NoShowEpisodes(filter: filter, query: query)
            .listRowSeparator(.hidden)
        }
        ForEach(identifiers, id: \.self) { FoundEpisodeRow(id: $0, show: show, list: list) }
      }
    }
    .listRowBackground(Color.clear)
  }
}

private struct FoundEpisodeRow: View {
  let id: PersistentIdentifier
  let show: Show
  let list: EpisodeList

  var body: some View {
    ShowEpisodeRow(episode: list.episode(id), show: show)
  }
}

private struct ShowEpisodeRow: View {
  /// Nil when it was deleted and the list hasn't dropped it yet.
  let episode: Episode?
  let show: Show

  var body: some View {
    // Always one row, so a list doesn't read every episode to count its rows.
    VStack(spacing: 0) {
      if let episode {
        EpisodeCell(
          episode: episode, showsShow: false,
          showsArtwork: episode.artworkURL != nil && episode.artworkURL != show.artworkURL,
          target: .occurrence(
            episode, PlaybackOccurrence(context: .show(show.id), entryID: episode.id))
        )
      }
    }
    .listRowInsets(.bottom, 0)
    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
      if let episode {
        DownloadAction(episode: episode, swipe: true)
        SaveEpisodeAction(episode: episode)
          .tint(.orange)
      }
    }
    .swipeActions(edge: .leading, allowsFullSwipe: false) {
      if let episode {
        PlayedEpisodeAction(episode: episode)
          .tint(PodvelinStyle.accent)
      }
    }
  }
}

private struct NoShowEpisodes: View {
  let filter: EpisodeFilter
  var query = ""

  var body: some View {
    if !query.isEmpty {
      ContentUnavailableView.search(text: query)
    } else if filter == .all {
      ContentUnavailableView("No Playable Episodes", systemImage: "waveform")
    } else {
      ContentUnavailableView {
        Label {
          Text(filter.emptyTitle)
        } icon: {
          Image(systemName: "line.3.horizontal.decrease")
        }
      } description: {
        Text("Choose a different filter to see more episodes.")
      }
    }
  }
}
