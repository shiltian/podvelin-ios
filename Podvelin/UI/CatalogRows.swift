import SwiftUI

struct ShowRow: View {
  let show: PodcastShow

  var body: some View {
    NavigationLink(value: PodvelinRoute.show(show)) {
      HStack(spacing: 12) {
        PodcastArtwork(url: show.artworkURL, title: show.title, size: 48, corner: 9)
        VStack(alignment: .leading, spacing: 3) {
          Text(show.title).font(.headline)
          if !show.author.isEmpty {
            Text(show.author).font(.subheadline).foregroundStyle(.secondary)
          }
        }
      }
      .padding(.vertical, 3)
    }
  }
}

struct EpisodeRow: View {
  @Environment(PodvelinModel.self) private var model
  var episode: Episode
  var occurrence: PlaybackOccurrence? = nil
  var play: (() -> Void)? = nil

  var body: some View {
    let active = model.playback.isCurrent(episode.id, as: occurrence)
    let state = active ? model.playback.controlState : .play
    HStack(spacing: 8) {
      NavigationLink(value: PodvelinRoute.episode(episode)) {
        HStack(spacing: 11) {
          PodcastArtwork(url: episode.artworkURL, title: episode.showTitle, size: 48, corner: 9)
          VStack(alignment: .leading, spacing: 4) {
            Text(episode.title)
              .font(.subheadline.weight(.semibold))
              .lineLimit(3)
            EpisodeMetadata(episode: episode, showTitle: true)
              .lineLimit(2)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
      }

      Button {
        if let play { play() } else { model.playOrPause(episode) }
      } label: {
        PlaybackGlyph(state: state, circular: true, spinnerTint: PodvelinStyle.accent)
          .font(.title2)
          .frame(minWidth: 44, minHeight: 44)
          .contentShape(.rect)
      }
      .tint(PodvelinStyle.accent)
      .buttonStyle(.borderless)
      .accessibilityLabel(state.actionTitle(for: episode.title))
    }
    .contextMenu {
      EpisodeActions(episode: episode)
    }
  }

}

struct EpisodeActions: View {
  @Environment(PodvelinModel.self) private var model
  let episode: Episode

  var body: some View {
    SaveEpisodeAction(episode: episode)
    Button("Add to Playlist", systemImage: "text.badge.plus") {
      model.sheet = .addToPlaylist(episode)
    }
    if model.playback.currentEpisode != nil {
      Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
        model.playback.playNext(episode)
      }
    }
    Button("Add to Queue", systemImage: "text.append") {
      model.playback.addToQueue(episode)
    }
    DownloadAction(episode: episode)
    PlayedEpisodeAction(episode: episode)
    if !episode.transcriptSources.isEmpty || episode.isDownloaded {
      Button("Transcript", systemImage: "text.quote") {
        model.sheet = .transcript(episode)
      }
    }
  }
}

struct SaveEpisodeAction: View {
  @Environment(PodvelinModel.self) private var model
  let episode: Episode

  var body: some View {
    Button(
      episode.isSaved ? "Remove from Saved" : "Save Episode",
      systemImage: episode.isSaved ? "bookmark.slash" : "bookmark"
    ) {
      model.perform { try model.library.toggleSave(episode) }
    }
  }
}

struct PlayedEpisodeAction: View {
  @Environment(PodvelinModel.self) private var model
  let episode: Episode

  var body: some View {
    let played = episode.isPlayed
    Button(
      played ? "Mark Unplayed" : "Mark Played", systemImage: played ? "circle" : "checkmark.circle"
    ) {
      model.playback.setPlayed(!played, for: [episode], addingToHistory: true)
    }
  }
}

struct DownloadAction: View {
  @Environment(PodvelinModel.self) private var model
  let episode: Episode
  var swipe = false

  var body: some View {
    if let download = episode.download {
      switch download.status {
      case .transferring:
        Button("Cancel Download", systemImage: "xmark.circle", role: swipe ? nil : .destructive) {
          model.removeDownload(download)
        }
        .tint(.red)
      case .available:
        Button("Remove Download", systemImage: "trash", role: swipe ? nil : .destructive) {
          model.removeDownload(download)
        }
        .tint(.red)
      case .failed:
        Button("Download Again", systemImage: "arrow.clockwise") {
          model.download(episode)
        }
      }
    } else {
      Button("Download Episode", systemImage: "arrow.down.circle") {
        model.download(episode)
      }
    }
  }
}
