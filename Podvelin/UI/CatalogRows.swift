import SwiftData
import SwiftUI

/// A show from the library or a directory search. Once the show is stored, the row shows
/// what its feed provided, such as artwork the directory didn't have. A listing at an
/// address the publisher moved shows the show stored at the new one.
struct ShowRow: View {
  let listing: PodcastShow
  /// Offers Follow, as Apple Podcasts' search results do.
  var offersFollow = false
  @Query private var aliases: [FeedAlias]

  init(show: PodcastShow, offersFollow: Bool = false) {
    listing = show
    self.offersFollow = offersFollow
    _aliases = Query(FeedAlias.of(show.feedURL))
  }

  var body: some View {
    StoredShowRow(
      listing: listing, id: aliases.first?.showID ?? listing.id, offersFollow: offersFollow)
  }
}

private struct StoredShowRow: View {
  let listing: PodcastShow
  let offersFollow: Bool
  @Query private var stored: [Show]
  @State private var followFailure: String?

  init(listing: PodcastShow, id: String, offersFollow: Bool) {
    self.listing = listing
    self.offersFollow = offersFollow
    _stored = Query(Show.withID(id))
  }

  var body: some View {
    let show = stored.first?.metadata ?? listing
    if offersFollow {
      // The row opens the show, except for its Follow button, and says there if it failed.
      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 12) {
          NavigationLink(value: PodvelinRoute.show(listing)) {
            label(for: show)
              .frame(maxWidth: .infinity, alignment: .leading)
              .contentShape(.rect)
          }
          .buttonStyle(.plain)
          FollowShowButton(
            listing: listing, isFollowed: stored.first?.isFollowed == true,
            failure: $followFailure)
        }
        if let followFailure, stored.first?.isFollowed != true {
          Label(
            String(localized: "Couldn’t follow this show. \(followFailure)"),
            systemImage: "exclamationmark.circle"
          )
          .font(.footnote)
          .foregroundStyle(.secondary)
        }
      }
      .navigationLinkIndicatorVisibility(.hidden)
    } else {
      NavigationLink(value: PodvelinRoute.show(listing)) { label(for: show) }
    }
  }

  private func label(for show: PodcastShow) -> some View {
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

/// Follows a search result's show, as Apple Podcasts' Follow button there does, and leaves you
/// on the results. It looks like the one on the show's page, and once you follow the show, its
/// checkmark says so; you unfollow from the show's page.
private struct FollowShowButton: View {
  @Environment(PodvelinModel.self) private var model
  let listing: PodcastShow
  let isFollowed: Bool
  @Binding var failure: String?
  @State private var following = false

  var body: some View {
    Group {
      if isFollowed {
        Image(systemName: "checkmark")
          .fontWeight(.semibold)
          .foregroundStyle(PodvelinStyle.accent)
          .accessibilityLabel("Following")
      } else if following {
        ProgressView()
          .accessibilityLabel("Following \(listing.title)")
      } else {
        Button {
          follow()
        } label: {
          Label("Follow", systemImage: "plus")
            .labelStyle(.iconOnly)
            .fontWeight(.semibold)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .accessibilityLabel("Follow \(listing.title)")
      }
    }
    .frame(minWidth: 44, minHeight: 44)
  }

  private func follow() {
    following = true
    failure = nil
    Task {
      defer { following = false }
      do {
        try await model.follow(listing)
      } catch {
        failure = error.localizedDescription
      }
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
  /// What the row or page plays, so a transcript plays the episode the same way.
  var target: PlaybackTarget? = nil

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
    if !isPlaying, model.offersTranscript(for: episode) {
      Button("Transcript", systemImage: "text.quote") {
        model.sheet = .transcript(episode, target: target ?? .episode(episode))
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
      model.toggleSave(episode)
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
