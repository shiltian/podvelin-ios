import SwiftData
import SwiftUI

/// A show from the library or a directory search. Once the show is stored, the row shows
/// what its feed provided, such as artwork the directory didn't have. A listing at an
/// address the publisher moved shows the show stored at the new one.
struct ShowRow: View {
  let listing: PodcastShow
  /// Offers Follow, as search results do.
  var offersFollow = false
  /// Called when following fails, so the list can bring Follow and why it failed into view.
  var followFailed: (FollowFailureLayout) -> Void = { _ in }
  @Query private var aliases: [FeedAlias]

  init(
    show: PodcastShow, offersFollow: Bool = false,
    followFailed: @escaping (FollowFailureLayout) -> Void = { _ in }
  ) {
    listing = show
    self.offersFollow = offersFollow
    self.followFailed = followFailed
    _aliases = Query(FeedAlias.of(show.feedURL))
  }

  var body: some View {
    StoredShowRow(
      listing: listing, id: aliases.first?.showID ?? listing.id, offersFollow: offersFollow,
      followFailed: followFailed)
  }
}

/// How tall a search result is, and its Follow with why following failed, at its end.
struct FollowFailureLayout {
  var row: CGFloat
  var controls: CGFloat
}

private struct StoredShowRow: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  let listing: PodcastShow
  let offersFollow: Bool
  let followFailed: (FollowFailureLayout) -> Void
  @Query private var stored: [Show]
  @State private var following = false
  @State private var followFailure: String?
  /// Whether the list is yet to hear that following failed, which it does once Follow and the
  /// reason under it are laid out.
  @State private var reportsFailure = false

  init(
    listing: PodcastShow, id: String, offersFollow: Bool,
    followFailed: @escaping (FollowFailureLayout) -> Void
  ) {
    self.listing = listing
    self.offersFollow = offersFollow
    self.followFailed = followFailed
    _stored = Query(Show.withID(id))
  }

  var body: some View {
    let show = stored.first?.metadata ?? listing
    if offersFollow {
      // The row opens the show, except for its Follow button, and says there if it failed.
      let link = NavigationLink(value: PodvelinRoute.show(listing)) {
        label(for: show)
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      Group {
        if dynamicTypeSize.isAccessibilitySize {
          // At accessibility sizes Follow goes under the show, so the reason it failed is right
          // under it however tall the show's title and publisher are.
          VStack(alignment: .leading, spacing: 8) {
            link
            followControls(
              VStack(alignment: .leading, spacing: 4) {
                followButton
                failureReason
              })
          }
        } else {
          followControls(
            VStack(alignment: .leading, spacing: 4) {
              HStack(spacing: 12) {
                link
                followButton
              }
              failureReason
            })
        }
      }
      .coordinateSpace(.named(Self.rowSpaceName))
      .navigationLinkIndicatorVisibility(.hidden)
    } else {
      NavigationLink(value: PodvelinRoute.show(listing)) { label(for: show) }
    }
  }

  private var followButton: some View {
    FollowShowButton(
      title: listing.title, isFollowed: stored.first?.isFollowed == true, following: following,
      follow: follow)
  }

  @ViewBuilder private var failureReason: some View {
    if let followFailure, stored.first?.isFollowed != true {
      Label(
        String(localized: "Couldn’t follow this show. \(followFailure)"),
        systemImage: "exclamationmark.circle"
      )
      .font(.footnote)
      .foregroundStyle(.secondary)
    }
  }

  /// Follow and the reason under it, at the end of the row, which the list brings into view
  /// when following fails.
  private func followControls(_ controls: some View) -> some View {
    controls
      .onGeometryChange(for: CGRect.self) {
        $0.frame(in: .named(Self.rowSpaceName))
      } action: {
        frame in
        guard reportsFailure else { return }
        reportsFailure = false
        followFailed(FollowFailureLayout(row: frame.maxY, controls: frame.height))
      }
  }

  private nonisolated static let rowSpaceName = "Search result"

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

  private func follow() {
    following = true
    followFailure = nil
    Task {
      defer { following = false }
      do {
        try await model.follow(listing)
      } catch {
        followFailure = error.localizedDescription
        reportsFailure = true
      }
    }
  }
}

/// Follows a search result's show, and leaves you on the results. It looks like the one on the
/// show's page, and once you follow the show, its checkmark says so; you unfollow from the
/// show's page.
private struct FollowShowButton: View {
  let title: String
  let isFollowed: Bool
  let following: Bool
  let follow: () -> Void

  var body: some View {
    Group {
      if isFollowed {
        Image(systemName: "checkmark")
          .fontWeight(.semibold)
          .foregroundStyle(PodvelinStyle.accent)
          .accessibilityLabel("Following")
      } else if following {
        ProgressView()
          .accessibilityLabel("Following \(title)")
      } else {
        Button(action: follow) {
          Label("Follow", systemImage: "plus")
            .labelStyle(.iconOnly)
            .fontWeight(.semibold)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .accessibilityLabel("Follow \(title)")
      }
    }
    .frame(minWidth: 44, minHeight: 44)
  }
}

/// An episode's menu, wherever it's offered.
struct EpisodeActions: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.sheet) private var sheet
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
      sheet.wrappedValue = .addToPlaylist(episode)
    }
    if !isPlaying, !model.playback.isCurrent(episode.id) {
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
    if case .continuation = target {
      RemoveFromContinuePlayingAction(episode: episode)
    }
    if let url = episode.websiteURL ?? episode.show?.applePodcastsURL ?? episode.show?.websiteURL {
      ShareLink(item: url, subject: Text(episode.title)) {
        Label("Share Episode", systemImage: "square.and.arrow.up")
      }
    }
    if !isPlaying, model.offersTranscript(for: episode) {
      Button("Transcript", systemImage: "text.quote") {
        sheet.wrappedValue = .transcript(episode, target: target ?? .episode(episode))
      }
    }
    if offersShow {
      Divider()
      GoToShowAction(episode: episode)
    }
  }
}

/// Takes an episode you don't mean to finish out of Continue Playing, without marking it played.
struct RemoveFromContinuePlayingAction: View {
  @Environment(PodvelinModel.self) private var model
  let episode: Episode
  var swipe = false

  var body: some View {
    if !model.playback.isCurrent(episode.id) || !model.playback.isPlaybackRequested {
      Button(swipe ? "Remove" : "Remove from Continue Playing", systemImage: "minus.circle") {
        model.playback.removeFromContinuePlaying(episode)
      }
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
        if !swipe, model.downloads.networkWait(of: download) != nil {
          Button("Download Now", systemImage: "arrow.down.circle") { model.download(episode) }
        }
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
