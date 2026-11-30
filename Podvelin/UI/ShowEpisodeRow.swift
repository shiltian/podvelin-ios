import SwiftUI

struct ShowEpisodeRow: View {
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  let episode: PodcastEpisode
  let artwork: Bool
  var subtitle: String? = nil
  var continuation: PlaybackContinuation? = nil
  var playbackContext: PlaybackContextID? = nil
  let play: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      NavigationLink(value: PodvelinRoute.episode(episode)) {
        HStack(alignment: .top, spacing: 12) {
          VStack(alignment: .leading, spacing: 3) {
            if let subtitle {
              Text(subtitle)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(PodvelinStyle.accent)
            }
            if let date = episode.publishedAt {
              Text(date, format: .dateTime.month(.abbreviated).day().year())
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
            }
            Text(episode.title)
              .font(.headline)
              .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
            if !episode.summary.isEmpty {
              Text(episode.summary)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .multilineTextAlignment(.leading)

          if artwork && !dynamicTypeSize.isAccessibilitySize {
            PodcastArtwork(url: episode.artworkURL, title: episode.showTitle, size: 76, corner: 12)
          }
        }
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .navigationLinkIndicatorVisibility(.hidden)
      .contextMenu {
        EpisodeActions(episode: episode)
      }

      EpisodeRowControls(
        episode: episode, continuation: continuation, playbackContext: playbackContext, play: play)
    }
    .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 9 : 4)
  }
}

struct EpisodeRowControls: View {
  enum Style {
    case standard
    case shelf
    case onDarkShelf

    var tint: Color { self == .onDarkShelf ? PodvelinStyle.mint : PodvelinStyle.accent }
    var iconColor: Color { self == .onDarkShelf ? .white.opacity(0.68) : .secondary }
    var compact: Bool { self != .standard }
  }

  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  let episode: PodcastEpisode
  var continuation: PlaybackContinuation? = nil
  var playbackContext: PlaybackContextID? = nil
  var style: Style = .standard
  let play: () -> Void

  var body: some View {
    if dynamicTypeSize.isAccessibilitySize {
      stackedControls
    } else {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: style.compact ? 4 : 8) {
          playback.fixedSize(horizontal: true, vertical: false)
          Spacer(minLength: 0)
          actions
        }
        stackedControls
      }
    }
  }

  private var stackedControls: some View {
    VStack(alignment: .leading, spacing: 2) {
      playback
      actions.frame(maxWidth: .infinity, alignment: .trailing)
    }
  }

  private var playback: some View {
    EpisodePlaybackControl(
      episode: episode, continuation: continuation, playbackContext: playbackContext, style: style,
      play: play)
  }

  private var actions: some View {
    HStack(spacing: style.compact ? 3 : 6) {
      EpisodeDownloadBadge(episode: episode)
      Menu {
        EpisodeActions(episode: episode)
      } label: {
        Image(systemName: "ellipsis")
          .font((style.compact ? Font.subheadline : .body).weight(.semibold))
          .frame(width: 44, height: 44)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("More options for \(episode.title)")
    }
    .foregroundStyle(style.iconColor)
  }
}

private struct EpisodePlaybackControl: View {
  @Environment(PodvelinModel.self) private var model
  @ScaledMetric(relativeTo: .subheadline) private var glyphSize = 18.0
  let episode: PodcastEpisode
  let continuation: PlaybackContinuation?
  let playbackContext: PlaybackContextID?
  let style: EpisodeRowControls.Style
  let play: () -> Void

  var body: some View {
    let playback = model.playback
    let current =
      continuation.map { playback.isCurrent($0) }
      ?? playbackContext.map { playback.isCurrent(context: $0, entryID: episode.id) }
      ?? (playback.currentEpisode?.id == episode.id)
    let state = current ? playback.controlState : .play
    let saved = current ? nil : playback.savedProgress(for: episode, in: playbackContext)
    let position = current ? playback.position : continuation?.position ?? saved?.position ?? 0
    let length =
      current && playback.duration > 0 ? playback.duration : saved?.duration ?? episode.duration
    let duration = length.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    let played = !current && position == 0 && playback.isPlayed(episode)
    let time =
      duration.map { compactTime(max(0, $0 - position)) }
      ?? (position > 0 ? PodvelinStyle.time(position) : nil)
    let title =
      if state == .retry {
        Text("Retry")
      } else if played {
        Text("Played")
      } else {
        time.map { Text(verbatim: $0) } ?? Text(state.actionTitle())
      }

    Button(action: play) {
      HStack(spacing: style.compact ? 6 : 8) {
        PlaybackGlyph(state: state, spinnerTint: style.tint)
          .font(.subheadline.weight(.semibold))
          .frame(width: style.compact ? glyphSize - 2 : glyphSize, height: glyphSize)
        if position > 0, let duration {
          ProgressView(value: min(position / duration, 1))
            .progressViewStyle(.linear)
            .tint(style.tint)
            .frame(width: style.compact ? 28 : 36)
            .accessibilityHidden(true)
        }
        title
          .font(.subheadline.weight(.semibold))
          .monospacedDigit()
      }
      .foregroundStyle(style.tint)
      .padding(.horizontal, style.compact ? 10 : 12)
      .padding(.vertical, style.compact ? 6 : 8)
      .background(style.tint.opacity(0.12), in: .capsule)
      .frame(minHeight: 44)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .disabled(!model.playbackRestored)
    .accessibilityLabel(
      state == .play && position > 0
        ? Text("Resume \(episode.title)") : state.actionTitle(for: episode)
    )
    .accessibilityValue(
      accessibilityStatus(
        played: played, time: time, hasDuration: duration != nil, position: position))
  }

  private func accessibilityStatus(
    played: Bool, time: String?, hasDuration: Bool, position: Double
  ) -> Text {
    if played { return Text("Played") }
    guard let time else { return Text(verbatim: "") }
    guard position > 0 else { return Text(verbatim: time) }
    return hasDuration ? Text("\(time) remaining") : Text("\(time) elapsed")
  }

  private func compactTime(_ seconds: Double) -> String {
    seconds < 60 ? PodvelinStyle.time(seconds) : PodvelinStyle.duration(seconds, width: .narrow)
  }
}

private struct EpisodeDownloadBadge: View {
  @Environment(PodvelinModel.self) private var model
  let episode: PodcastEpisode

  var body: some View {
    if let download = model.downloads.download(for: episode) {
      switch download.status {
      case .available where model.downloads.isDownloaded(episode.id):
        Image(systemName: "arrow.down.circle.fill")
          .accessibilityLabel("Downloaded")
      case .transferring:
        ProgressView()
          .controlSize(.small)
          .accessibilityLabel("Downloading")
      default:
        EmptyView()
      }
    }
  }
}
