import SwiftData
import SwiftUI

extension EpisodeFilter {
  var title: LocalizedStringKey {
    switch self {
    case .all: "All Episodes"
    case .unplayed: "Unplayed"
    case .saved: "Saved"
    case .downloaded: "Downloaded"
    }
  }
}

/// A show's episodes, or the first few of them as a preview. The filter applies in the
/// store, so a preview fetches only the rows it shows.
struct ShowEpisodeSection: View {
  private static let previewCount = 8

  @Environment(PodvelinModel.self) private var model
  let show: Show
  let filter: EpisodeFilter
  let query: String
  let preview: Bool
  /// Every episode the show lists that passes the filter, for See All.
  let episodeCount: Int
  private let listing: EpisodeListing
  @Query private var dated: [Episode]
  @Query private var undated: [Episode]

  init(
    show: Show, order: EpisodeOrder, filter: EpisodeFilter, query: String, preview: Bool,
    episodeCount: Int
  ) {
    self.show = show
    self.filter = filter
    self.query = query
    self.preview = preview
    self.episodeCount = episodeCount
    let listing = EpisodeListing(
      showID: show.id, order: order, filter: filter, inSequence: show.isSerial)
    self.listing = listing
    var dated = listing.dated
    var undated = listing.undated
    if preview {
      dated.fetchLimit = listing.fetchLimit(for: Self.previewCount)
      undated.fetchLimit = listing.fetchLimit(for: Self.previewCount)
    }
    _dated = Query(dated)
    _undated = Query(undated)
  }

  var body: some View {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let episodes = visibleEpisodes(matching: term)
    let destination = PodvelinRoute.showEpisodes(show, filter)

    Section {
      if preview {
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
      }

      if episodes.isEmpty {
        if !term.isEmpty {
          ContentUnavailableView.search(text: term)
        } else if filter == .all {
          ContentUnavailableView("No Playable Episodes", systemImage: "waveform")
        } else {
          ContentUnavailableView {
            Label("No Matching Episodes", systemImage: "line.3.horizontal.decrease")
          } description: {
            Text("Choose a different filter to see more episodes.")
          }
        }
      }

      ForEach(episodes) { episode in
        EpisodeCell(
          episode: episode, showsShow: false,
          showsArtwork: episode.artworkURL != nil && episode.artworkURL != show.artworkURL,
          target: .occurrence(
            episode, PlaybackOccurrence(context: .show(show.id), entryID: episode.id))
        )
        .listRowInsets(.bottom, 0)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
          DownloadAction(episode: episode, swipe: true)
          SaveEpisodeAction(episode: episode)
            .tint(.orange)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
          PlayedEpisodeAction(episode: episode)
            .tint(PodvelinStyle.accent)
        }
      }

      if preview, episodeCount > episodes.count {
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

  private func visibleEpisodes(matching term: String) -> [Episode] {
    let listed = listing.arrange(dated: dated, undated: undated)
    let matching =
      term.isEmpty ? listed : listed.filter { $0.title.localizedStandardContains(term) }
    return preview ? Array(matching.prefix(Self.previewCount)) : matching
  }
}
