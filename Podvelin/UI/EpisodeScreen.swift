import SwiftUI

struct EpisodeScreen: View {
  @Environment(PodvelinModel.self) private var model
  @State private var hasDeviceTranscript = false
  let episode: PodcastEpisode

  var body: some View {
    let current = model.playback.currentEpisode?.id == episode.id
    let state = current ? model.playback.controlState : .play
    let saved = model.library.isSaved(episode)
    ScrollView {
      VStack(alignment: .leading, spacing: 19) {
        PodcastArtwork(url: episode.artworkURL, title: episode.showTitle, size: 150, corner: 18)
        VStack(alignment: .leading, spacing: 6) {
          Text(episode.showTitle).font(.subheadline.weight(.semibold))
            .foregroundStyle(PodvelinStyle.accent)
          Text(episode.title).font(.largeTitle.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
          EpisodeMetadata(episode: episode)
        }

        ViewThatFits(in: .horizontal) {
          HStack { actions(state: state, saved: saved) }
          VStack(alignment: .leading, spacing: 10) { actions(state: state, saved: saved) }
        }

        if let download = model.downloads.download(for: episode) {
          DownloadStatusLabel(download: download)
        }
        if !episode.transcriptSources.isEmpty || model.downloads.isDownloaded(episode.id)
          || hasDeviceTranscript
        {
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
            Text(episode.summary)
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
      let found = await TranscriptStore.shared.hasDeviceCopy(for: episode)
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
  private func actions(state: PlaybackController.ControlState, saved: Bool) -> some View {
    Button {
      model.playOrPause(episode)
    } label: {
      PlaybackActionLabel(
        state: state, idleTitle: "Play Episode", spinnerTint: PodvelinStyle.onAccent
      )
      .foregroundStyle(PodvelinStyle.onAccent)
    }
    .buttonStyle(.borderedProminent)
    .disabled(!model.playbackRestored)
    .controlSize(.large)

    Button {
      model.editLibrary { try await model.library.toggleSave(episode) }
    } label: {
      Label(saved ? "Saved" : "Save", systemImage: saved ? "bookmark.fill" : "bookmark")
    }
    .buttonStyle(.bordered)
    .controlSize(.large)
  }
}
