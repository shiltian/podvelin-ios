import SwiftData
import SwiftUI

/// A show from the library or a directory search. Once the show is stored, the row shows
/// what its feed provided, such as artwork the directory didn't have. A listing at an
/// address the publisher moved shows the show stored at the new one.
struct ShowRow: View {
  let listing: PodcastShow
  @Query private var aliases: [FeedAlias]

  init(show: PodcastShow) {
    listing = show
    let digest = PodcastURL.digest(show.feedURL.absoluteString)
    var descriptor = FetchDescriptor<FeedAlias>(predicate: #Predicate { $0.digest == digest })
    descriptor.fetchLimit = 1
    _aliases = Query(descriptor)
  }

  var body: some View {
    StoredShowRow(listing: listing, id: aliases.first?.showID ?? listing.id)
  }
}

private struct StoredShowRow: View {
  let listing: PodcastShow
  @Query private var stored: [Show]

  init(listing: PodcastShow, id: String) {
    self.listing = listing
    var descriptor = FetchDescriptor<Show>(predicate: #Predicate { $0.id == id })
    descriptor.fetchLimit = 1
    _stored = Query(descriptor)
  }

  var body: some View {
    let show = stored.first?.metadata ?? listing
    NavigationLink(value: PodvelinRoute.show(listing)) {
      HStack(spacing: 12) {
        PodcastArtwork(
          url: show.artworkURL ?? listing.artworkURL, title: show.title, size: 48, corner: 9)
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

/// An episode's menu, wherever it's offered.
struct EpisodeActions: View {
  @Environment(PodvelinModel.self) private var model
  let episode: Episode
  /// Offers Go to Show, except in the show's own lists.
  var offersShow = true
  /// The menu of the player, which plays the episode and has a control for its transcript.
  var isPlaying = false

  var body: some View {
    SaveEpisodeAction(episode: episode)
    Button("Add to Playlist", systemImage: "text.badge.plus") {
      model.sheet = .addToPlaylist(episode)
    }
    if !isPlaying {
      if model.playback.currentEpisode != nil {
        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
          model.playback.playNext(episode)
        }
      }
      Button("Add to Queue", systemImage: "text.append") {
        model.playback.addToQueue(episode)
      }
    }
    DownloadAction(episode: episode)
    PlayedEpisodeAction(episode: episode)
    if !isPlaying, !episode.transcriptSources.isEmpty || episode.isDownloaded {
      Button("Transcript", systemImage: "text.quote") {
        model.sheet = .transcript(episode)
      }
    }
    if offersShow {
      Divider()
      GoToShowAction(episode: episode)
    }
  }
}

struct GoToShowAction: View {
  @Environment(\.navigate) private var navigate
  let episode: Episode

  var body: some View {
    if let show = episode.show {
      Button("Go to Show", systemImage: "square.stack") { navigate(.show(show.metadata)) }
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
      model.setPlayed(!played, for: [episode], addingToHistory: true)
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
