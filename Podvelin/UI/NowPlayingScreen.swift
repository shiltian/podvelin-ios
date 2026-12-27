import AVKit
import SwiftUI

struct MiniPlayer: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.tabViewBottomAccessoryPlacement) private var placement
  @Environment(\.horizontalSizeClass) private var sizeClass
  let openPlayer: (NowPlayingScreen.Stage?) -> Void

  var body: some View {
    if let episode = model.playback.currentEpisode {
      let compact = placement == .inline
      let wide = sizeClass == .regular && !compact
      let detail =
        model.playback.isWaitingForConnection
        ? String(localized: "Waiting for connection")
        : model.playback.errorMessage ?? episode.showTitle
      HStack(spacing: compact ? 2 : 6) {
        let details = Button {
          openPlayer(nil)
        } label: {
          HStack(spacing: 10) {
            PodcastArtwork(
              url: episode.effectiveArtworkURL, title: episode.showTitle, size: compact ? 30 : 36,
              corner: 7)
            VStack(alignment: .leading, spacing: 1) {
              Text(episode.title).font(.subheadline.weight(.semibold)).lineLimit(1)
              Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .frame(maxWidth: .infinity, alignment: .leading)
          }
          .frame(minHeight: 44)
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(episode.title), \(detail)")
        .accessibilityHint("Opens Now Playing")

        if wide {
          RateMenu()
          skipButton(forward: false)
        } else {
          details
        }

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

        if !compact { skipButton(forward: true) }
        if wide {
          details
          Menu {
            EpisodeActions(episode: episode, isPlaying: true)
          } label: {
            tool("Episode Options", icon: "ellipsis")
          }
          Button {
            openPlayer(.transcript)
          } label: {
            tool("Transcript", icon: "quote.bubble")
          }
          Button {
            openPlayer(.queue)
          } label: {
            tool("Queue", icon: "list.bullet")
          }
        }
      }
      .buttonStyle(.plain)
      .font(.title3.weight(.medium))
      .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
      .padding(.leading, 8)
      .padding(.trailing, 2)
    }
  }

  private func tool(_ name: LocalizedStringKey, icon: String) -> some View {
    Label(name, systemImage: icon)
      .labelStyle(.iconOnly)
      .frame(width: 44, height: 44)
      .contentShape(.rect)
  }

  private func skipButton(forward: Bool) -> some View {
    Button {
      model.playback.skip(
        by: forward ? PlaybackController.forwardInterval : -PlaybackController.rewindInterval)
    } label: {
      Image(systemName: forward ? "goforward.30" : "gobackward.15")
        .frame(width: 44, height: 44)
        .contentShape(.rect)
    }
    .accessibilityLabel(forward ? "Skip forward 30 seconds" : "Skip back 15 seconds")
  }
}

struct NowPlayingScreen: View {
  static let transitionID = "now-playing"

  @Environment(PodvelinModel.self) private var model
  @Environment(\.sheet) private var sheet
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var panel: Panel?
  /// The color of the artwork the player showed last.
  @State private var artworkTint: Color?
  /// Opened from the MiniPlayer or the Now Playing toolbar.
  @State var stage: Stage?
  let closePlayer: () -> Void

  private enum Panel: String, Identifiable {
    case gain, video

    var id: Self { self }
  }

  enum Stage {
    case queue, transcript
  }

  var body: some View {
    VStack(spacing: 0) {
      playerHandle
      if let episode = model.playback.currentEpisode {
        GeometryReader { geometry in
          playerLayout(episode, available: geometry.size)
        }
        // The keyboard, for transcript search, covers the controls rather than squeezing the
        // transcript out.
        .ignoresSafeArea(.keyboard)
      } else {
        ContentUnavailableView("Nothing Playing", systemImage: "waveform")
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background {
      PlayerBackdrop(artworkTint: backdropTint)
    }
    .foregroundStyle(.white)
    .tint(.white)
    .preferredColorScheme(.dark)
    .accessibilityAction(.escape, closePlayer)
    .podvelinIssueAlert(enabled: panel == nil && sheet.wrappedValue == nil)
    .podvelinSheets(presenting: true)
    .sheet(item: $panel) { panel in
      switch panel {
      case .gain:
        GainScreen()
      case .video:
        VideoPlaybackSheet(player: model.playback.videoPlayer)
      }
    }
  }

  /// The color of the playing episode's artwork, read from memory as the player appears.
  private var backdropTint: Color {
    guard let episode = model.playback.currentEpisode else {
      return ArtworkStore.Artwork.fallbackTint
    }
    return ArtworkStore.shared.cachedTint(for: episode.effectiveArtworkURL) ?? artworkTint
      ?? ArtworkStore.Artwork.fallbackTint
  }

  private var playerHandle: some View {
    Button(action: closePlayer) {
      Capsule()
        .fill(.white.opacity(0.4))
        .frame(width: 36, height: 5)
        .frame(width: 88, height: 44)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Close Player")
    .frame(maxWidth: .infinity)
    // On iPad the standard full-screen presentation has no interactive dismissal.
    .simultaneousGesture(
      DragGesture().onEnded { drag in
        if drag.translation.height > 44 && drag.translation.height > abs(drag.translation.width) {
          closePlayer()
        }
      },
      isEnabled: UIDevice.current.userInterfaceIdiom == .pad
    )
  }

  @ViewBuilder
  private func playerLayout(_ episode: Episode, available: CGSize) -> some View {
    if available.width >= 700 && available.height >= 520 {
      // On iPad the artwork and transport stay together while the queue or transcript
      // opens alongside them. Both columns fit inside the current window.
      let column = min(520, (available.width - 96) / 2)
      let tight = available.height < 700 || dynamicTypeSize.isAccessibilitySize
      VStack(spacing: 12) {
        HStack(spacing: 40) {
          VStack(spacing: tight ? 8 : 18) {
            artworkStage(episode)
              .frame(maxHeight: column)
            episodeHeading(episode)
            controls(spacing: tight ? 4 : 12, compactTransport: false, separateToolbar: true)
          }
          .frame(width: column)
          if let stage {
            stageContent(stage, episode)
              .frame(maxWidth: 620)
              .transition(.opacity)
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        playerToolbar(wide: true)
      }
      .padding(.horizontal, 28)
      .padding(.bottom, 12)
    } else if available.width > available.height {
      HStack(spacing: 32) {
        if let stage {
          stageContent(stage, episode)
            .frame(maxWidth: available.width * 0.45)
            .transition(.opacity)
        } else {
          // As wide as the space is tall, less the vertical padding. A layout pass during
          // presentation can report almost no height.
          artworkStage(episode)
            .frame(maxWidth: max(0, min(available.height - 16, available.width * 0.42)))
            .transition(.opacity)
        }
        VStack(spacing: 8) {
          episodeHeading(episode)
          controls(spacing: 4, compactTransport: true)
        }
        .frame(maxWidth: 460)
      }
      .padding(.horizontal, 24)
      .padding(.vertical, 8)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      // A short screen draws the transport smaller. Larger text takes its room from the
      // spacing and the artwork instead, so play, pause, and skip keep their size. The queue
      // or the transcript takes the artwork's place, and gives way to the controls the same
      // way, scrolling above them.
      let short = available.height < 600
      let tight = short || dynamicTypeSize.isAccessibilitySize
      VStack(spacing: tight ? 12 : 24) {
        if let stage {
          VStack(spacing: tight ? 8 : 12) {
            stageHeading(episode)
            stageContent(stage, episode)
          }
          .transition(.opacity)
        } else {
          artworkStage(episode)
            .frame(maxHeight: 520)
            .transition(.opacity)
        }
        VStack(spacing: tight ? 8 : 18) {
          if stage == nil { episodeHeading(episode) }
          controls(spacing: tight ? 4 : 14, compactTransport: short)
        }
        .layoutPriority(1)
      }
      .frame(maxWidth: 520)
      .padding(.horizontal, 28)
      .padding(.bottom, tight ? 8 : 20)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  /// The artwork eases back while paused, as in the system players.
  private func artworkStage(_ episode: Episode) -> some View {
    let scale = model.playback.isPlaybackRequested || reduceMotion ? 1 : 0.86
    return GeometryReader { geometry in
      let side = min(geometry.size.width, geometry.size.height)
      ZStack {
        if side >= 24 {
          cover(episode, size: side)
            .scaleEffect(scale)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .animation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.2), value: scale)
  }

  private func cover(_ episode: Episode, size: CGFloat) -> some View {
    let corner = min(14, size * 0.04)
    return PodcastArtwork(
      url: episode.effectiveArtworkURL, title: episode.showTitle, size: size, corner: corner
    ) {
      artworkTint = $0
    }
    .shadow(color: .black.opacity(0.35), radius: 24, y: 14)
  }

  @ViewBuilder
  private func stageContent(_ stage: Stage, _ episode: Episode) -> some View {
    switch stage {
    case .queue:
      QueueList()
    case .transcript:
      EpisodeTranscript(episode: episode, inPlayer: true)
        .id(episode.id)
        // As the queue's: larger, a paragraph takes more than the room the controls leave it.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
  }

  /// While the queue or transcript shows, the episode stays in view above it, its artwork
  /// small.
  private func stageHeading(_ episode: Episode) -> some View {
    HStack(spacing: 12) {
      if !dynamicTypeSize.isAccessibilitySize {
        PodcastArtwork(
          url: episode.effectiveArtworkURL, title: episode.showTitle, size: 56, corner: 6)
      }
      episodeHeading(episode)
    }
  }

  /// The controls keep their height. The heading, and then the artwork, give way to them.
  private func controls(spacing: CGFloat, compactTransport: Bool, separateToolbar: Bool = false)
    -> some View
  {
    VStack(spacing: spacing) {
      PlaybackScrubber()
      PlaybackIssueStatus()
      PlaybackTransport(compact: compactTransport)
      SystemVolumeControl()
      if !separateToolbar { playerToolbar(wide: false) }
    }
    .fixedSize(horizontal: false, vertical: true)
    .layoutPriority(1)
  }

  private func playerToolbar(wide: Bool) -> some View {
    PlayerToolbar(
      wide: wide,
      showsTranscript: stage == .transcript,
      toggleTranscript: { toggle(.transcript) },
      showGain: { panel = .gain },
      showsQueue: stage == .queue,
      toggleQueue: { toggle(.queue) })
  }

  /// Shows the queue or transcript alongside the artwork, or in its place in a small window.
  private func toggle(_ shown: Stage) {
    withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) {
      stage = stage == shown ? nil : shown
    }
  }

  private func episodeHeading(_ episode: Episode) -> some View {
    let playlist: String? =
      if case .playlist = model.playback.context {
        model.contextName(model.playback.context)
      } else {
        nil
      }
    // At accessibility sizes the titles take more lines, from the artwork's room, so the
    // episode stays recognizable. The title has the room first. Past Accessibility 3 they
    // stop growing: larger, a compact screen fits only a few words of them.
    let large = dynamicTypeSize.isAccessibilitySize
    return HStack(alignment: .center, spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text(episode.title)
          .font(.title3.weight(.semibold))
          .lineLimit(large ? 6 : 2)
          .layoutPriority(1)
          .accessibilityAddTraits(.isHeader)
        Text([episode.showTitle, playlist].compactMap { $0 }.joined(separator: " · "))
          .font(.body)
          .foregroundStyle(.white.opacity(0.65))
          .lineLimit(large ? 2 : 1)
      }
      .dynamicTypeSize(...DynamicTypeSize.accessibility3)
      .frame(maxWidth: .infinity, alignment: .leading)

      Menu {
        nowPlayingMenu(episode)
      } label: {
        Image(systemName: "ellipsis")
          .font(.body.weight(.bold))
          // Stays inside its circle at any text size.
          .dynamicTypeSize(...DynamicTypeSize.xxLarge)
          .frame(width: 30, height: 30)
          .background(.white.opacity(0.18), in: .circle)
          .frame(width: 44, height: 44)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Episode Options")
    }
  }

  @ViewBuilder
  private func nowPlayingMenu(_ episode: Episode) -> some View {
    if episode.isVideo {
      Button("Watch Video", systemImage: "play.rectangle") { panel = .video }
    }
    EpisodeActions(episode: episode, isPlaying: true)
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
