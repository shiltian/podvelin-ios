import SwiftUI

enum WatchStyle {
  /// The iPhone app's accent in dark mode.
  static let accent = Color(red: 0.49, green: 0.88, blue: 0.74)
}

/// Episodes as cards, the centered one full size and those around it smaller.
struct EpisodeCards<Header: View>: View {
  let title: LocalizedStringKey?
  let episodes: [WatchEpisode]
  let empty: LocalizedStringKey?
  /// The show whose page lists them.
  var foundIn: PodcastShow? = nil
  @ViewBuilder let header: Header

  var body: some View {
    List {
      Section {
        ForEach(episodes) { EpisodeCard(episode: $0, foundIn: foundIn) }
      } header: {
        VStack(alignment: .leading, spacing: 6) {
          if let title { PageTitle(title) }
          header
        }
        .textCase(nil)
      }
    }
    .listStyle(.carousel)
    .overlay {
      if episodes.isEmpty, let empty {
        Text(empty)
          .font(.footnote)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          .padding(.top, 50)
      }
    }
  }
}

extension EpisodeCards where Header == EmptyView {
  init(title: LocalizedStringKey, episodes: [WatchEpisode], empty: LocalizedStringKey) {
    self.init(title: title, episodes: episodes, empty: empty) { EmptyView() }
  }
}

/// A page's large title, which scrolls with it.
struct PageTitle: View {
  let title: LocalizedStringKey

  init(_ title: LocalizedStringKey) { self.title = title }

  var body: some View {
    Text(title)
      .font(.title2)
      .foregroundStyle(.tint)
      .accessibilityAddTraits(.isHeader)
  }
}

struct EpisodeCard: View {
  @Environment(WatchModel.self) private var model
  @State private var artwork: CGImage?
  @State private var tint: Color?
  @State private var showsActions = false
  let episode: WatchEpisode
  var foundIn: PodcastShow? = nil

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 8) {
        ArtworkView(image: artwork)
        Text(episode.showTitle)
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(2)
        Spacer(minLength: 0)
        Button {
          showsActions = true
        } label: {
          Image(systemName: "ellipsis")
            .font(.caption2.bold())
            .frame(width: 24, height: 24)
            .background(.white.opacity(0.45), in: .circle)
            .contentShape(.circle.inset(by: -8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("More")
      }
      Text(episode.title)
        .font(.headline)
        .lineLimit(2)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
      HStack(spacing: 4) {
        status
        Spacer(minLength: 0)
        if episode.isSaved {
          Image(systemName: "bookmark.fill").accessibilityLabel("Saved")
        }
      }
      .font(.caption)
      .foregroundStyle(.secondary)
    }
    .padding(.vertical, 6)
    .contentShape(.rect)
    .onTapGesture { open() }
    .listItemTint(tint)
    .task(id: episode.artworkURL) {
      guard let url = episode.artworkURL, let image = await WatchArtwork.shared.image(at: url)
      else { return }
      artwork = image
      tint = image.cardTint
    }
    .confirmationDialog(episode.title, isPresented: $showsActions) { actions }
  }

  private func open() {
    found()
    model.play(episode)
    model.showNowPlaying()
  }

  private func found() {
    if let foundIn { model.find(episode, in: foundIn) }
  }

  @ViewBuilder
  private var status: some View {
    let isPlaying = model.player.episode?.id == episode.id && model.player.isPlaybackRequested
    if episode.isPlayed {
      Image(systemName: "checkmark").accessibilityHidden(true)
      Text("Played")
    } else {
      Image(systemName: isPlaying ? "waveform" : "play.fill")
        .font(.caption2)
        .accessibilityLabel(isPlaying ? "Playing" : "Play")
      if let timeLeft { Text(timeLeft) }
    }
    switch model.downloads.state(of: episode) {
    case .available:
      Image(systemName: "arrow.down.circle.fill").accessibilityLabel("Downloaded")
    case .downloading(let fraction):
      ProgressView(value: fraction ?? 0)
        .progressViewStyle(.circular)
        .frame(width: 14, height: 14)
        .accessibilityLabel("Downloading")
    case .failed:
      Image(systemName: "exclamationmark.circle").accessibilityLabel("Download Failed")
    case .none:
      EmptyView()
    }
  }

  @ViewBuilder
  private var actions: some View {
    if case .available = model.downloads.state(of: episode) {
      Button("Remove Download") { model.removeDownload(of: episode) }
    } else {
      Button("Download") {
        found()
        model.download(episode)
      }
    }
    Button(episode.isSaved ? "Unsave" : "Save") {
      found()
      model.toggleSave(episode)
    }
    if !episode.isPlayed {
      Button("Mark as Played") {
        found()
        model.markPlayed(episode)
      }
    }
    if foundIn == nil, let show = model.shelf.shows.first(where: { $0.id == episode.showID }) {
      Button("Go to Show") { model.path.append(.show(show.show)) }
    }
  }

  private var timeLeft: String? {
    guard let duration = episode.duration, duration > 0 else { return nil }
    let left = Duration.seconds(max(60, duration - episode.position))
      .formatted(.units(allowed: [.hours, .minutes], width: .narrow))
    return episode.position > 0 ? String(localized: "\(left) left") : left
  }
}
