import SwiftUI

enum ShowEpisodeFilter: CaseIterable, Identifiable {
  case all, unplayed, saved, downloaded

  var id: Self { self }

  var title: LocalizedStringKey {
    switch self {
    case .all: "All Episodes"
    case .unplayed: "Unplayed"
    case .saved: "Saved"
    case .downloaded: "Downloaded"
    }
  }
}

struct ShowEpisodeSection: View {
  private static let previewCount = 8

  @Environment(PodvelinModel.self) private var model
  let feed: PodcastFeed
  let orderedEpisodes: [PodcastEpisode]
  let filter: ShowEpisodeFilter
  let query: String
  let preview: Bool

  var body: some View {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let episodes = visibleEpisodes(matching: term)
    let destination = PodvelinRoute.showEpisodes(feed.show)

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
        } else if feed.episodes.isEmpty {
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
        ShowEpisodeRow(
          episode: episode,
          artwork: episode.artworkURL != nil && episode.artworkURL != feed.show.artworkURL,
          playbackContext: .show(feed.show.id)
        ) {
          model.playOrPause(episode, in: feed)
        }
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

      if preview, feed.episodes.count > episodes.count {
        NavigationLink(value: destination) {
          Text("See All (\(feed.episodes.count.formatted()))")
            .foregroundStyle(PodvelinStyle.accent)
            .frame(minHeight: 44, alignment: .leading)
        }
        .accessibilityIdentifier("show-see-all")
      }
    }
    .listRowBackground(PodvelinStyle.surface)
  }

  private func visibleEpisodes(matching term: String) -> ArraySlice<PodcastEpisode> {
    let episodes = orderedEpisodes
    let limit = preview ? Self.previewCount : episodes.count
    if filter == .all, term.isEmpty { return episodes.prefix(limit) }

    let matches: (PodcastEpisode) -> Bool
    switch filter {
    case .all:
      matches = { _ in true }
    case .unplayed:
      let played = model.playback.playedEpisodeIDs
      matches = { !played.contains($0.id) }
    case .saved:
      let saved = Set(model.library.savedEpisodes.map(\.id))
      matches = { saved.contains($0.id) }
    case .downloaded:
      matches = { model.downloads.isDownloaded($0.id) }
    }
    return Array(
      episodes.lazy.filter {
        matches($0) && (term.isEmpty || $0.title.localizedStandardContains(term))
      }.prefix(limit)
    )[...]
  }
}
