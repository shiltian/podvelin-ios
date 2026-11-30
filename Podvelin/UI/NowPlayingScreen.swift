import AVKit
import SwiftUI

struct MiniPlayer: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.tabViewBottomAccessoryPlacement) private var placement
  let openPlayer: () -> Void

  var body: some View {
    if let episode = model.playback.currentEpisode {
      let compact = placement == .inline
      HStack(spacing: compact ? 2 : 6) {
        Button(action: openPlayer) {
          HStack(spacing: 10) {
            PodcastArtwork(
              url: episode.artworkURL, title: episode.showTitle, size: compact ? 30 : 36, corner: 7)
            VStack(alignment: .leading, spacing: 1) {
              Text(episode.title).font(.subheadline.weight(.semibold)).lineLimit(1)
              Text(episode.showTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }
          .frame(minHeight: 44)
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(episode.title), \(episode.showTitle)")
        .accessibilityHint("Opens Now Playing")

        let state = model.playback.controlState
        Button {
          model.playback.togglePlayback()
        } label: {
          PlaybackGlyph(state: state, spinnerTint: PodvelinStyle.accent)
            .font(.title3.weight(.semibold))
            .frame(width: 44, height: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(state.actionTitle()))

        if !compact {
          Button {
            model.playback.skip(by: PlaybackController.forwardInterval)
          } label: {
            Image(systemName: "goforward.30")
              .font(.title3.weight(.medium))
              .frame(width: 44, height: 44)
              .contentShape(.rect)
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Skip forward 30 seconds")
        }
      }
      .padding(.leading, 8)
      .padding(.trailing, 2)
    }
  }
}

struct NowPlayingScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @State private var panel: Panel?
  @State private var artworkTint = PlayerBackdrop.fallbackTint
  @State private var showsPlaybackIssue = false
  let closePlayer: () -> Void
  let dismissalPan: PlayerDismissPan

  private enum Panel: String, Identifiable {
    case queue, gain, transcript, video, playlists

    var id: Self { self }
  }

  var body: some View {
    VStack(spacing: 0) {
      playerHandle
      if let episode = model.playback.currentEpisode {
        GeometryReader { geometry in
          playerLayout(episode, available: geometry.size)
        }
      } else {
        ContentUnavailableView("Nothing Playing", systemImage: "waveform")
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background {
      PlayerBackdrop(
        artworkTint: model.playback.currentEpisode == nil
          ? PlayerBackdrop.fallbackTint : artworkTint
      )
    }
    .foregroundStyle(.white)
    .tint(PodvelinStyle.mint)
    .accessibilityAction(.escape, closePlayer)
    .alert("Playback Issue", isPresented: $showsPlaybackIssue) {
      Button("Try Again") { model.playback.retry() }
      Button("OK", role: .cancel) {}
    } message: {
      Text(model.playback.errorMessage ?? "")
    }
    .podvelinIssueAlert(enabled: panel == nil)
    .sheet(item: $panel) { panel in
      switch panel {
      case .queue:
        QueueScreen()
      case .gain:
        GainScreen()
      case .transcript:
        if let episode = model.playback.currentEpisode {
          EpisodeTranscript(episode: episode).id(episode.id)
        }
      case .video:
        VideoPlaybackSheet(player: model.playback.videoPlayer)
      case .playlists:
        if let episode = model.playback.currentEpisode {
          PlaylistPicker(episode: episode)
        }
      }
    }
  }

  private var playerHandle: some View {
    Button(action: closePlayer) {
      Capsule()
        .fill(.white.opacity(0.45))
        .frame(width: 46, height: 4)
        .frame(width: 88, height: 44)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Close Player")
    .frame(maxWidth: .infinity)
    .contentShape(.rect)
    .gesture(dismissalPan)
  }

  @ViewBuilder
  private func playerLayout(_ episode: PodcastEpisode, available: CGSize) -> some View {
    if available.width > available.height {
      let width = min(820, max(0, available.width - 40))
      HStack(spacing: 20) {
        VStack(spacing: 8) {
          artworkStage(episode, widthFraction: 1)
          episodeHeading(episode, compact: true)
        }
        .frame(width: min(320, width * 0.39))

        controls(compact: true)
          .frame(maxWidth: .infinity)
      }
      .frame(width: width)
      .padding(.vertical, 8)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      let compact = available.height < 600 || dynamicTypeSize.isAccessibilitySize
      let spacing: CGFloat = compact ? 8 : 12
      VStack(spacing: spacing) {
        artworkStage(episode, widthFraction: 0.74)
        VStack(spacing: spacing) {
          episodeHeading(episode, compact: compact)
          controls(compact: compact)
        }
        .fixedSize(horizontal: false, vertical: true)
      }
      .frame(maxWidth: 510)
      .padding(.horizontal, compact ? 16 : 22)
      .padding(.vertical, spacing)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  private func artworkStage(_ episode: PodcastEpisode, widthFraction: CGFloat) -> some View {
    GeometryReader { geometry in
      let size = min(340, geometry.size.width * widthFraction, geometry.size.height)
      ZStack {
        if size >= 24 {
          cover(episode, size: size)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .contentShape(.rect)
      .gesture(dismissalPan)
    }
  }

  private func cover(_ episode: PodcastEpisode, size: CGFloat) -> some View {
    let corner = min(20, size * 0.12)
    return PodcastArtwork(
      url: episode.artworkURL, title: episode.showTitle, size: size, corner: corner
    ) {
      artworkTint = PlayerBackdrop.tint(from: $0)
    }
    .overlay {
      RoundedRectangle(cornerRadius: corner)
        .strokeBorder(.white.opacity(0.14), lineWidth: 1)
        .allowsHitTesting(false)
    }
    .shadow(color: .black.opacity(0.32), radius: 20, y: 12)
  }

  private func controls(compact: Bool) -> some View {
    VStack(alignment: .leading, spacing: compact ? 8 : 11) {
      PlaybackScrubber(compact: compact)
      PlaybackTransport(compact: compact)
      PlaybackOptions(compact: compact) { panel = .gain }
      PlaybackTools(
        compact: compact,
        showTranscript: { panel = .transcript },
        showQueue: { panel = .queue }
      )
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  private func episodeHeading(_ episode: PodcastEpisode, compact: Bool) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      if !compact, let published = episode.publishedAt {
        Text(published, format: .dateTime.month(.abbreviated).day().year())
          .font(.footnote.weight(.medium))
          .foregroundStyle(.secondary)
      }
      HStack(spacing: 8) {
        Text(episode.title)
          .font((compact ? Font.title3 : .title2).weight(.bold))
          .lineLimit(compact ? 2 : 3)
          .accessibilityAddTraits(.isHeader)
          .frame(maxWidth: .infinity, alignment: .leading)

        Menu {
          nowPlayingMenu(episode)
        } label: {
          Image(systemName: "ellipsis")
            .font(.system(size: 20, weight: .semibold))
            .frame(width: 44, height: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Episode Options")
      }
      Text(episode.showTitle)
        .font(.subheadline.weight(.medium))
        .foregroundStyle(PodvelinStyle.mint)
        .lineLimit(1)
      if case .playlist = model.playback.context,
        let context = model.contextName(model.playback.context)
      {
        Label(context, systemImage: "music.note.list")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder
  private func nowPlayingMenu(_ episode: PodcastEpisode) -> some View {
    SaveEpisodeAction(episode: episode)
    Button("Add to Playlist", systemImage: "text.badge.plus") { panel = .playlists }
    if episode.isVideo {
      Button("Watch Video", systemImage: "play.rectangle") { panel = .video }
    }
    DownloadAction(episode: episode)
    if model.playback.errorMessage != nil {
      Button("Playback Issue", systemImage: "exclamationmark.circle") {
        showsPlaybackIssue = true
      }
    }
  }
}

private struct VideoPlaybackSheet: View {
  @Environment(\.dismiss) private var dismiss
  let player: AVPlayer

  var body: some View {
    NavigationStack {
      PlayerSurface(player: player)
        .background(.black)
        .navigationTitle("Video")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          Button("Done") { dismiss() }
        }
    }
  }

  private struct PlayerSurface: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
      let controller = AVPlayerViewController()
      controller.updatesNowPlayingInfoCenter = false
      controller.player = player
      return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
      if controller.player !== player { controller.player = player }
    }
  }
}
