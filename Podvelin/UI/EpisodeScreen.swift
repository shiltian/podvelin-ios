import SwiftUI

struct EpisodeScreen: View {
  @Environment(PodvelinModel.self) private var model
  @State private var hasDeviceTranscript = false
  let episode: Episode
  /// What the play button plays, when it's more than the episode on its own.
  var target: PlaybackTarget? = nil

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

        ViewThatFits(in: .horizontal) {
          HStack { actions(saved: saved) }
          VStack(alignment: .leading, spacing: 10) { actions(saved: saved) }
        }

        if let download = episode.download {
          DownloadStatusLabel(download: download)
        }
        if model.offersTranscript(for: episode, hasDeviceCopy: hasDeviceTranscript) {
          Button {
            model.sheet = .transcript(episode, target: playTarget)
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
    .task(id: model.sheet?.id) {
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
  private func actions(saved: Bool) -> some View {
    EpisodePlayButton(episode: episode, target: playTarget)

    Button {
      model.perform { try model.library.toggleSave(episode) }
    } label: {
      Label(saved ? "Saved" : "Save", systemImage: saved ? "bookmark.fill" : "bookmark")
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
