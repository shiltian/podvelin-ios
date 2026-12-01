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
  let show: Show
  let orderedEpisodes: [Episode]
  let filter: ShowEpisodeFilter
  let query: String
  let preview: Bool

  var body: some View {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let episodes = visibleEpisodes(matching: term)
    let destination = PodvelinRoute.showEpisodes(show)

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
        } else if orderedEpisodes.isEmpty {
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
          occurrence: PlaybackOccurrence(context: .show(show.id), entryID: episode.id)
        ) {
          model.playOrPause(episode, in: show)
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

      if preview, orderedEpisodes.count > episodes.count {
        NavigationLink(value: destination) {
          Text("See All (\(orderedEpisodes.count.formatted()))")
            .foregroundStyle(PodvelinStyle.accent)
            .frame(minHeight: 44, alignment: .leading)
        }
        .accessibilityIdentifier("show-see-all")
      }
    }
    .listRowBackground(PodvelinStyle.surface)
  }

  private func visibleEpisodes(matching term: String) -> ArraySlice<Episode> {
    let episodes = orderedEpisodes
    let limit = preview ? Self.previewCount : episodes.count
    if filter == .all, term.isEmpty { return episodes.prefix(limit) }

    let matches: (Episode) -> Bool
    switch filter {
    case .all: matches = { _ in true }
    case .unplayed: matches = { !$0.isPlayed }
    case .saved: matches = \.isSaved
    case .downloaded: matches = \.isDownloaded
    }
    return Array(
      episodes.lazy.filter {
        matches($0) && (term.isEmpty || $0.title.localizedStandardContains(term))
      }.prefix(limit)
    )[...]
  }
}
