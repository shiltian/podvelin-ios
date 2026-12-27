import SwiftUI

struct ShowRow: View {
  @State private var artwork: CGImage?
  let show: PodcastShow

  var body: some View {
    NavigationLink(value: WatchPage.show(show)) {
      HStack(spacing: 8) {
        ArtworkView(image: artwork)
        VStack(alignment: .leading, spacing: 1) {
          Text(show.title).font(.headline).lineLimit(2)
          if !show.author.isEmpty {
            Text(show.author).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
          }
        }
      }
      .padding(.vertical, 4)
    }
    .task(id: show.artworkURL) {
      if let url = show.artworkURL { artwork = await WatchArtwork.shared.image(at: url) }
    }
  }
}

struct SearchScreen: View {
  @Environment(WatchModel.self) private var model
  @State private var query = ""
  @State private var results: [PodcastShow]?
  @State private var issue: String?

  var body: some View {
    List {
      Section {
        TextField("Podcasts", text: $query)
        if let issue {
          Text(issue).font(.footnote).foregroundStyle(.secondary)
        } else if let results {
          if results.isEmpty { Text("No results.").foregroundStyle(.secondary) }
          ForEach(results) { ShowRow(show: $0) }
        } else if !query.isEmpty {
          ProgressView().frame(maxWidth: .infinity).listRowBackground(Color.clear)
        }
      } header: {
        PageTitle("Search").textCase(nil)
      }
    }
    .task(id: query) {
      // Coming back from a show keeps what was found.
      guard results == nil || query != searched else { return }
      results = nil
      issue = nil
      guard !query.isEmpty else { return }
      do {
        let found = try await model.catalog.search(query)
        try Task.checkCancellation()
        results = found
        searched = query
      } catch where !Task.isCancelled {
        issue = error.localizedDescription
      } catch {}
    }
  }

  @State private var searched = ""
}

/// A show's page: following it, and its episodes as its feed lists them.
struct ShowScreen: View {
  /// How many episodes the page lists.
  private static let limit = 100

  @Environment(WatchModel.self) private var model
  @State private var artwork: CGImage?
  @State private var episodes: [WatchEpisode]?
  @State private var issue: String?
  let show: PodcastShow

  var body: some View {
    let known = Dictionary(
      model.shelf.episodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    EpisodeCards(
      title: nil,
      episodes: (episodes ?? []).map { known[$0.id] ?? model.shelf.current($0) },
      empty: nil, foundIn: show
    ) {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 8) {
          ArtworkView(image: artwork)
          Text(show.title)
            .font(.headline)
            .foregroundStyle(.tint)
            .lineLimit(3)
            .accessibilityAddTraits(.isHeader)
        }
        let isFollowed = model.isFollowed(show)
        Button(
          isFollowed ? "Following" : "Follow", systemImage: isFollowed ? "checkmark" : "plus"
        ) {
          model.toggleFollow(show)
        }
        if let issue {
          Text(issue).font(.footnote).foregroundStyle(.secondary)
        } else if episodes == nil {
          ProgressView().frame(maxWidth: .infinity)
        } else if episodes?.isEmpty == true {
          Text("No episodes the watch can play.").font(.footnote).foregroundStyle(.secondary)
        }
      }
      .padding(.bottom, 6)
    }
    .task {
      guard episodes == nil else { return }
      if let url = show.artworkURL {
        Task { artwork = await WatchArtwork.shared.image(at: url) }
      }
      do {
        let feed = try await model.catalog.feed(of: show)
        let order = feed.show.isSerial ? EpisodeOrder.oldest : .newest
        let rate = model.shelf.rate(of: show)
        episodes = order.arrange(feed.episodes, date: \.publishedAt, identifier: \.id)
          .lazy.compactMap { WatchEpisode($0, rate: rate) }.prefix(Self.limit).map { $0 }
      } catch where !Task.isCancelled {
        issue = error.localizedDescription
      } catch {}
    }
  }
}
