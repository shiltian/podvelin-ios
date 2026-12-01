import SwiftUI

/// The episode row used in every list: show pages, Home collections, Library, Search, and
/// playlists. The play control shows the same state and remaining time everywhere.
struct EpisodeCell: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  let episode: Episode
  /// Shows artwork and the show name, for lists that mix shows.
  var showsShow = true
  /// Shows artwork for an episode on its own show's page when it differs from the show's.
  var showsArtwork: Bool? = nil
  var continuation: PlaybackContinuation? = nil
  /// The show or playlist this row belongs to, and the occurrence within it.
  var occurrence: PlaybackOccurrence? = nil
  var play: (() -> Void)? = nil

  var body: some View {
    let artwork = (showsArtwork ?? showsShow) && !dynamicTypeSize.isAccessibilitySize
    HStack(alignment: .top, spacing: 12) {
      if artwork {
        NavigationLink(value: PodvelinRoute.episode(episode)) {
          PodcastArtwork(url: episode.artworkURL, title: episode.showTitle, size: 56, corner: 8)
        }
        .buttonStyle(.plain)
        .accessibilityHidden(true)
      }
      VStack(alignment: .leading, spacing: 2) {
        NavigationLink(value: PodvelinRoute.episode(episode)) {
          VStack(alignment: .leading, spacing: 3) {
            caption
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
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)

        EpisodeRowControls(
          episode: episode, continuation: continuation, occurrence: occurrence
        ) {
          if let play {
            play()
          } else {
            model.playOrPause(episode, resumingLatestProgress: true)
          }
        }
      }
    }
    .navigationLinkIndicatorVisibility(.hidden)
    .contextMenu { EpisodeActions(episode: episode) }
    .padding(.top, dynamicTypeSize.isAccessibilitySize ? 9 : 6)
  }

  /// The date, then the show name, which truncates first.
  private var caption: some View {
    let date = episode.publishedAt.map(Self.formattedDate)
    let parts = [date, showsShow ? episode.showTitle : nil].compactMap { $0 }
    return Text(parts.joined(separator: " · "))
      .font(.caption.weight(.semibold))
      .foregroundStyle(.secondary)
      .lineLimit(1)
  }

  private static func formattedDate(_ date: Date) -> String {
    let sameYear = Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
    return sameYear
      ? date.formatted(.dateTime.month(.abbreviated).day())
      : date.formatted(.dateTime.month(.abbreviated).day().year())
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
  let episode: Episode
  var continuation: PlaybackContinuation? = nil
  var occurrence: PlaybackOccurrence? = nil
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
      episode: episode, continuation: continuation, occurrence: occurrence, style: style,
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
  let episode: Episode
  let continuation: PlaybackContinuation?
  let occurrence: PlaybackOccurrence?
  let style: EpisodeRowControls.Style
  let play: () -> Void

  var body: some View {
    let playback = model.playback
    let occurrence = continuation?.occurrence ?? self.occurrence
    let current = playback.isCurrent(episode.id, as: occurrence)
    let state = current ? playback.controlState : .play
    let position =
      current
      ? playback.position
      : continuation?.position ?? playback.savedPosition(for: episode, in: occurrence?.context)
    let duration = current && playback.duration > 0 ? playback.duration : episode.knownDuration
    let played = !current && position == 0 && episode.isPlayed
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
    .accessibilityLabel(
      state == .play && position > 0
        ? Text("Resume \(episode.title)") : state.actionTitle(for: episode.title)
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
  let episode: Episode

  var body: some View {
    if let download = episode.download {
      switch download.status {
      case .available:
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
