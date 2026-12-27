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
  /// What the row's play control plays, when it's more than the episode on its own: its
  /// occurrence in a show or playlist, or a Continue Playing item.
  var target: PlaybackTarget? = nil
  /// Offers Unsave among the row's controls, as Library's Saved does.
  var offersUnsave = false

  var body: some View {
    let artwork = (showsArtwork ?? showsShow) && !dynamicTypeSize.isAccessibilitySize
    // The text keeps to the leading edge with the artwork beside it, and the controls run
    // beneath both, so rows line up with or without artwork.
    VStack(alignment: .leading, spacing: 2) {
      // A List activates every navigation link in the row together. The text and
      // artwork must share one link so a single tap pushes just one episode page.
      NavigationLink(value: PodvelinRoute.episode(episode, target: target)) {
        HStack(alignment: .top, spacing: 12) {
          VStack(alignment: .leading, spacing: 3) {
            caption
            description
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .multilineTextAlignment(.leading)
          .fixedSize(horizontal: false, vertical: true)

          if artwork {
            PodcastArtwork(
              url: episode.effectiveArtworkURL, title: episode.showTitle, size: 90, corner: 4)
          }
        }
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityElement(children: .combine)

      EpisodeRowControls(
        episode: episode, target: target ?? .episode(episode), offersShow: showsShow,
        offersUnsave: offersUnsave)
    }
    .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
    .navigationLinkIndicatorVisibility(.hidden)
    .contextMenu { EpisodeActions(episode: episode, offersShow: showsShow, target: target) }
    .episodeRowAccessibility(
      episode, target: target ?? .episode(episode), source: showsShow ? episode.showTitle : nil,
      offersShow: showsShow
    )
    .padding(.top, dynamicTypeSize.isAccessibilitySize ? 9 : 6)
  }

  /// The title and summary share four lines, so a short title leaves more of the summary.
  /// At accessibility sizes the title stays whole.
  @ViewBuilder
  private var description: some View {
    let title = Text(episode.title).font(.headline)
    let summary = Text(episode.summary).font(.subheadline).foregroundStyle(.secondary)
    if dynamicTypeSize.isAccessibilitySize {
      title
      if !episode.summary.isEmpty { summary.lineLimit(2) }
    } else if episode.summary.isEmpty {
      title.lineLimit(4)
    } else {
      Text("\(title)\n\(summary)").lineLimit(4)
    }
  }

  /// The episode's type or number, the date, then the show name, which truncates first.
  private var caption: some View {
    ReleaseDate(date: episode.publishedAt) { date in
      Text(
        [episode.numberLabel, date, showsShow ? episode.showTitle : nil].compactMap { $0 }
          .joined(separator: " · ")
      )
      .font(.caption.weight(.semibold))
      .foregroundStyle(.secondary)
      .lineLimit(1)
    }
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
  let target: PlaybackTarget
  /// Offers Go to Show, except in the show's own lists.
  var offersShow = true
  /// Offers Unsave, which names itself, unlike the Download and More buttons beside it.
  var offersUnsave = false
  var style: Style = .standard

  var body: some View {
    if dynamicTypeSize.isAccessibilitySize {
      stackedControls
    } else {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: style.compact ? 4 : 8) {
          playback.fixedSize(horizontal: true, vertical: false)
          Spacer(minLength: 0)
          unsave
          actions
        }
        stackedControls
      }
    }
  }

  /// Under the play control, Unsave keeps to the leading edge, away from Download and More.
  private var stackedControls: some View {
    VStack(alignment: .leading, spacing: 2) {
      playback
      HStack(spacing: 8) {
        unsave
        Spacer(minLength: 0)
        actions
      }
    }
  }

  @ViewBuilder
  private var unsave: some View {
    if offersUnsave {
      UnsaveEpisodeButton(episode: episode).foregroundStyle(style.iconColor)
    }
  }

  private var playback: some View {
    EpisodePlaybackControl(episode: episode, target: target, style: style)
  }

  private var actions: some View {
    HStack(spacing: style.compact ? 3 : 6) {
      EpisodeDownloadButton(episode: episode)
      Menu {
        EpisodeActions(episode: episode, offersShow: offersShow, target: target)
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

/// What a row's play control shows for its target: its state, and the time left, or how far
/// it played when the length isn't known. The Episode page shows the same for its play button.
struct EpisodePlaybackStatus {
  let state: PlaybackController.ControlState
  let position: Double
  let duration: Double?
  let played: Bool
  let time: String?

  @MainActor init(episode: Episode, target: PlaybackTarget, playback: PlaybackController) {
    let current = playback.isLoaded(target)
    let position = playback.position(of: target)
    let duration = Self.duration(of: episode, target: target, playback: playback)
    state = playback.controlState(for: target)
    played = !current && position == 0 && episode.isPlayed
    time =
      duration.map { Self.compactTime(max(0, $0 - position)) }
      ?? (position > 0 ? PodvelinStyle.time(position) : nil)
    self.position = position
    self.duration = duration
  }

  /// The length the time left goes by: the player's while it has the target, otherwise the
  /// measured length, or the publisher's estimate before the episode has played. It doesn't
  /// read the playing time, so a view showing only it isn't redrawn as that moves.
  @MainActor static func duration(
    of episode: Episode, target: PlaybackTarget, playback: PlaybackController
  ) -> Double? {
    playback.isLoaded(target) && playback.duration > 0 ? playback.duration : episode.knownDuration
  }

  var title: Text {
    if state == .retry { return Text("Retry") }
    if played { return Text("Played") }
    return time.map { Text(verbatim: $0) } ?? Text(state.actionTitle())
  }

  /// What the control does, for VoiceOver.
  func actionLabel(for episode: Episode) -> Text {
    state == .play && position > 0
      ? Text("Resume \(episode.title)") : state.actionTitle(for: episode.title)
  }

  /// Whether the episode is played, or its time left or played, for VoiceOver and the car.
  var spokenStatus: String? {
    if played { return String(localized: "Played") }
    guard let time else { return nil }
    guard position > 0 else { return time }
    return duration != nil
      ? String(localized: "\(time) remaining") : String(localized: "\(time) elapsed")
  }

  private static func compactTime(_ seconds: Double) -> String {
    seconds < 60 ? PodvelinStyle.time(seconds) : PodvelinStyle.duration(seconds, width: .narrow)
  }
}

private struct EpisodePlaybackControl: View {
  @Environment(PodvelinModel.self) private var model
  @ScaledMetric(relativeTo: .subheadline) private var glyphSize = 18.0
  let episode: Episode
  let target: PlaybackTarget
  let style: EpisodeRowControls.Style

  var body: some View {
    let status = EpisodePlaybackStatus(episode: episode, target: target, playback: model.playback)
    Button {
      model.playOrPause(target)
    } label: {
      HStack(spacing: style.compact ? 6 : 8) {
        PlaybackGlyph(state: status.state, spinnerTint: style.tint)
          .font(.subheadline.weight(.semibold))
          .frame(width: style.compact ? glyphSize - 2 : glyphSize, height: glyphSize)
        if status.position > 0, let duration = status.duration {
          ProgressView(value: min(status.position / duration, 1))
            .progressViewStyle(.linear)
            .tint(style.tint)
            .frame(width: style.compact ? 28 : 36)
            .accessibilityHidden(true)
        }
        status.title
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
    .accessibilityLabel(status.actionLabel(for: episode))
    .accessibilityValue(Text(verbatim: status.spokenStatus ?? ""))
  }
}

extension View {
  /// Makes an episode row one element for VoiceOver: it reads the episode, opens its page, and
  /// offers the row's controls as actions. `source` names the show or playlist the row shows.
  /// Without VoiceOver, as with Voice Control, the row's controls stay their own elements.
  func episodeRowAccessibility(
    _ episode: Episode, target: PlaybackTarget, source: String?, offersShow: Bool = true
  ) -> some View {
    modifier(
      EpisodeRowAccessibility(
        episode: episode, target: target, source: source, offersShow: offersShow))
  }
}

/// Follows the player on its own, so only the row's description for VoiceOver is redrawn as
/// the playing time moves.
private struct EpisodeRowAccessibility: ViewModifier {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.navigate) private var navigate
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
  let episode: Episode
  let target: PlaybackTarget
  let source: String?
  let offersShow: Bool

  func body(content: Content) -> some View {
    if voiceOver {
      let status = EpisodePlaybackStatus(episode: episode, target: target, playback: model.playback)
      let details = [
        episode.numberLabel, episode.publishedAt.map { PodvelinStyle.releaseDate($0) }, source,
        status.spokenStatus, episode.isDownloaded ? String(localized: "Downloaded") : nil,
        episode.summary.isEmpty ? nil : episode.summary,
      ]
      content
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: episode.title))
        .accessibilityValue(Text(verbatim: details.compactMap { $0 }.joined(separator: ", ")))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { navigate(.episode(episode, target: target)) }
        .accessibilityActions {
          Button {
            model.playOrPause(target)
          } label: {
            status.actionLabel(for: episode)
          }
          EpisodeActions(episode: episode, offersShow: offersShow, target: target)
        }
    } else {
      content
    }
  }
}

/// Unsaves the episode from its row in Saved. The episode keeps its download and listening
/// progress.
private struct UnsaveEpisodeButton: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  let episode: Episode

  var body: some View {
    Button {
      // A second tap as the row leaves the list doesn't save the episode again.
      if episode.isSaved { model.toggleSave(episode) }
    } label: {
      Group {
        // At accessibility sizes the word alone fits beside Download and More on a compact
        // iPhone, where with its symbol it would be cut short.
        if dynamicTypeSize.isAccessibilitySize {
          Text("Unsave")
        } else {
          Label("Unsave", systemImage: "bookmark.slash")
        }
      }
      .font(.subheadline.weight(.semibold))
      .lineLimit(1)
      .padding(.horizontal, 4)
      .frame(minHeight: 44)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Unsave \(episode.title)")
  }
}

/// Downloads the episode: a download button until it's on the device, while it downloads, its
/// progress around a button that stops it, and once it's here, the mark the Episode page shows
/// for it, which offers Remove Download.
private struct EpisodeDownloadButton: View {
  @Environment(PodvelinModel.self) private var model
  let episode: Episode

  var body: some View {
    let download = episode.download
    switch download?.status {
    case .available:
      Menu {
        DownloadAction(episode: episode)
      } label: {
        Image(systemName: "checkmark.circle")
          .frame(minWidth: 44, minHeight: 44)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Downloaded")
    case .transferring:
      if let download {
        if let wait = model.downloads.networkWait(of: download) {
          Menu {
            Section {
              DownloadAction(episode: episode)
            } header: {
              Text(wait.title)
            }
          } label: {
            Image(systemName: "arrow.down.circle.dotted")
              .frame(minWidth: 44, minHeight: 44)
              .contentShape(.rect)
          }
          .buttonStyle(.plain)
          .accessibilityLabel(Text(wait.title))
        } else {
          TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let progress = model.downloads.progress(for: download)
            Button {
              model.removeDownload(download)
            } label: {
              DownloadProgressRing(progress: progress)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop Downloading \(episode.title)")
            .accessibilityValue(
              progress.map { Text($0, format: .percent.precision(.fractionLength(0))) } ?? Text(""))
          }
        }
      }
    case .failed, nil:
      Button {
        model.download(episode)
      } label: {
        Image(systemName: "arrow.down.circle.fill")
          .frame(minWidth: 44, minHeight: 44)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Download \(episode.title)")
    }
  }
}

/// A download's progress as a ring around a stop square. Until the download's size is known, a
/// short arc turns instead.
struct DownloadProgressRing: View {
  @ScaledMetric(relativeTo: .body) private var diameter = 19.0
  let progress: Double?

  var body: some View {
    let line = StrokeStyle(lineWidth: 2, lineCap: .round)
    ZStack {
      Circle().stroke(.foreground.opacity(0.25), style: line)
      if let progress {
        arc(to: progress, line: line).rotationEffect(.degrees(-90))
      } else {
        TimelineView(.animation) { context in
          let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
          arc(to: 0.25, line: line).rotationEffect(.degrees(turn * 360))
        }
      }
      Image(systemName: "stop.fill")
        .font(.system(size: diameter * 0.36))
    }
    .frame(width: diameter, height: diameter)
  }

  private func arc(to end: Double, line: StrokeStyle) -> some View {
    Circle().trim(from: 0, to: end).stroke(.foreground, style: line)
  }
}
