import SwiftData
import SwiftUI

/// An episode's page, until a feed refresh removes the episode because its publisher did.
struct EpisodeScreen: View {
  let episode: Episode
  /// What the play button plays, when it's more than the episode on its own.
  let target: PlaybackTarget?
  @Query private var stored: [Episode]

  init(episode: Episode, target: PlaybackTarget? = nil) {
    self.episode = episode
    self.target = target
    _stored = Query(Episode.withID(episode.id))
  }

  var body: some View {
    if stored.isEmpty {
      ContentUnavailableView(
        "Episode Unavailable", systemImage: "waveform",
        description: Text("The publisher removed this episode.")
      )
      .background(PodvelinStyle.background.ignoresSafeArea())
      .navigationTitle("Episode")
      .navigationBarTitleDisplayMode(.inline)
    } else {
      EpisodePage(episode: episode, target: target)
    }
  }
}

private struct EpisodePage: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.sheet) private var sheet
  @State private var hasDeviceTranscript = false
  let episode: Episode
  let target: PlaybackTarget?

  /// What the play button plays. The page outlasts the row that opened it.
  private var playTarget: PlaybackTarget { (target ?? .episode(episode)).lasting }

  var body: some View {
    let saved = episode.isSaved
    ScrollView {
      VStack(alignment: .leading, spacing: 19) {
        PodcastArtwork(url: episode.effectiveArtworkURL, title: episode.showTitle, size: 150, corner: 18)
        VStack(alignment: .leading, spacing: 6) {
          showLink
          Text(episode.title).font(.largeTitle.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
          EpisodeMetadata(episode: episode, target: playTarget)
        }

        // Play on its own line, so it keeps its place as the download control's title changes.
        VStack(alignment: .leading, spacing: 10) {
          EpisodePlayButton(episode: episode, target: playTarget)
          ViewThatFits(in: .horizontal) {
            HStack { libraryActions(saved: saved) }
            VStack(alignment: .leading, spacing: 10) { libraryActions(saved: saved) }
          }
        }

        if let download = episode.download, download.status == .failed {
          DownloadFailureReason(download: download)
        }
        if model.offersTranscript(for: episode, hasDeviceCopy: hasDeviceTranscript) {
          Button {
            sheet.wrappedValue = .transcript(episode, target: playTarget)
          } label: {
            Label("Read Transcript", systemImage: "text.quote")
          }
          .buttonStyle(.bordered)
        }

        if !episode.summary.isEmpty {
          Divider()
          VStack(alignment: .leading, spacing: 9) {
            SectionTitle("Episode Notes")
            Text(notes)
              .textSelection(.enabled)
          }
        }
        if let website = episode.websiteURL {
          Link(destination: website) {
            Label("Episode Website", systemImage: "arrow.up.right.square")
          }
          .font(.subheadline)
        }
      }
      .frame(maxWidth: 640, alignment: .leading)
      .padding(PodvelinStyle.inset)
      .frame(maxWidth: .infinity)
    }
    .background(PodvelinStyle.background.ignoresSafeArea())
    .navigationTitle("Episode")
    .navigationBarTitleDisplayMode(.inline)
    .task(id: sheet.wrappedValue?.id) {
      let found = await TranscriptStore.shared.hasDeviceCopy(for: episode.metadata)
      if !Task.isCancelled { hasDeviceTranscript = found }
    }
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          EpisodeActions(episode: episode, target: playTarget)
        } label: {
          Label("Episode Options", systemImage: "ellipsis.circle")
        }
      }
    }
  }

  @ViewBuilder
  private var showLink: some View {
    let title = Text(episode.showTitle).font(.subheadline.weight(.semibold))
    if let show = episode.show {
      NavigationLink(value: PodvelinRoute.show(show.metadata)) {
        HStack(spacing: 4) {
          title
          Image(systemName: "chevron.forward")
            .font(.caption.weight(.bold))
            .accessibilityHidden(true)
        }
        .foregroundStyle(PodvelinStyle.accent)
      }
      .buttonStyle(.plain)
      .accessibilityHint("Opens the show")
    } else {
      title.foregroundStyle(PodvelinStyle.accent)
    }
  }

  /// Show notes with the publisher's links when the feed provided them.
  private var notes: AttributedString {
    if let markdown = episode.notes,
      let linked = try? AttributedString(
        markdown: markdown,
        options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    {
      return linked
    }
    return AttributedString(episode.summary)
  }

  @ViewBuilder
  private func libraryActions(saved: Bool) -> some View {
    Button {
      model.toggleSave(episode)
    } label: {
      Label(saved ? "Saved" : "Save", systemImage: saved ? "bookmark.fill" : "bookmark")
    }
    .buttonStyle(.bordered)
    .controlSize(.large)

    EpisodeDownloadControl(episode: episode)
  }
}

/// The Episode page's download control: it downloads the episode, shows the download's progress
/// around a stop button, offers to remove the download once it's here, and to try again when it
/// failed. Rows and menus offer the same.
private struct EpisodeDownloadControl: View {
  @Environment(PodvelinModel.self) private var model
  let episode: Episode

  var body: some View {
    Group {
      if let download = episode.download {
        switch download.status {
        case .transferring:
          if let wait = model.downloads.networkWait(of: download) {
            Menu {
              DownloadAction(episode: episode)
            } label: {
              Label {
                Text(wait.title)
              } icon: {
                Image(systemName: "arrow.down.circle.dotted")
              }
            }
            .menuStyle(.button)
          } else {
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
              let progress = model.downloads.progress(for: download)
              Button {
                model.removeDownload(download)
              } label: {
                Label {
                  Text("Downloading")
                } icon: {
                  DownloadProgressRing(progress: progress)
                }
              }
              .accessibilityLabel("Stop Downloading")
              .accessibilityValue(
                progress.map { Text($0, format: .percent.precision(.fractionLength(0))) }
                  ?? Text(""))
            }
          }
        case .available:
          Menu {
            Button("Remove Download", systemImage: "trash", role: .destructive) {
              model.removeDownload(download)
            }
          } label: {
            Label("Downloaded", systemImage: "checkmark.circle")
          }
          .menuStyle(.button)
        case .failed:
          Button {
            model.download(episode)
          } label: {
            Label("Retry Download", systemImage: "arrow.clockwise")
          }
        }
      } else {
        Button {
          model.download(episode)
        } label: {
          Label("Download", systemImage: "arrow.down.circle")
        }
      }
    }
    .buttonStyle(.bordered)
    .controlSize(.large)
  }
}

/// The Episode page's play button. It follows the player on its own, so the page around it,
/// with its notes, isn't redrawn as the playing time moves. Where it resumes, it shows how
/// far you are and the time left, as the episode's rows do for the same target.
private struct EpisodePlayButton: View {
  @Environment(PodvelinModel.self) private var model
  let episode: Episode
  let target: PlaybackTarget

  var body: some View {
    let status = EpisodePlaybackStatus(episode: episode, target: target, playback: model.playback)
    let idleTitle: LocalizedStringKey = status.position > 0 ? "Resume" : "Play Episode"
    let progress = status.state == .retry ? nil : status.duration.map { status.position / $0 }
    let action = PlaybackActionLabel(
      state: status.state, idleTitle: idleTitle, spinnerTint: PodvelinStyle.onAccent)
    Button {
      model.playOrPause(target)
    } label: {
      if status.position > 0, let progress, let time = status.time {
        let left = HStack(spacing: 10) {
          ProgressView(value: min(progress, 1))
            .progressViewStyle(.linear)
            .tint(PodvelinStyle.onAccent)
            .frame(width: 36)
            .accessibilityHidden(true)
          Text("\(time) left")
            .monospacedDigit()
        }
        // On one line when it fits whole, so the page stacks its buttons rather than cut the
        // title short; otherwise the time left goes under it.
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 10) { action; left }
            .fixedSize()
          VStack(alignment: .leading, spacing: 6) { action; left }
        }
        .foregroundStyle(PodvelinStyle.onAccent)
      } else {
        action.foregroundStyle(PodvelinStyle.onAccent)
      }
    }
    .buttonStyle(.borderedProminent)
    .controlSize(.large)
    .accessibilityLabel(Text(status.state.actionTitle(idle: idleTitle)))
    .accessibilityValue(Text(verbatim: status.spokenStatus ?? ""))
  }
}
