import SwiftUI

struct EpisodeScreen: View {
  @Environment(PodvelinModel.self) private var model
  @State private var hasDeviceTranscript = false
  let episode: Episode
  /// What the play button plays, when it's more than the episode on its own.
  var target: PlaybackTarget? = nil

  /// What the play button plays. A Continue Playing item is kept as the episode in its show
  /// or playlist, since the page outlasts the item once something else plays.
  private var playTarget: PlaybackTarget {
    if case .continuation(let continuation) = target { return continuation.lastingTarget }
    return target ?? .episode(episode)
  }

  var body: some View {
    let saved = episode.isSaved
    ScrollView {
      VStack(alignment: .leading, spacing: 19) {
        PodcastArtwork(url: episode.artworkURL, title: episode.showTitle, size: 150, corner: 18)
        VStack(alignment: .leading, spacing: 6) {
          showLink
          Text(episode.title).font(.largeTitle.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
          EpisodeMetadata(episode: episode)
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
            model.sheet = .transcript(episode)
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
          EpisodeActions(episode: episode)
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
    EpisodePlayButton(target: playTarget)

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
/// with its notes, isn't redrawn as the playing time moves.
private struct EpisodePlayButton: View {
  @Environment(PodvelinModel.self) private var model
  let target: PlaybackTarget

  var body: some View {
    Button {
      model.playOrPause(target)
    } label: {
      PlaybackActionLabel(
        state: model.playback.controlState(for: target),
        idleTitle: model.playback.position(of: target) > 0 ? "Resume" : "Play Episode",
        spinnerTint: PodvelinStyle.onAccent
      )
      .foregroundStyle(PodvelinStyle.onAccent)
    }
    .buttonStyle(.borderedProminent)
    .controlSize(.large)
  }
}
