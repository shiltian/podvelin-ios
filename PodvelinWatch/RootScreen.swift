import SwiftUI
import WatchKit

enum WatchPage: Hashable {
  case home, library, search, upNext, saved, downloaded, latest, shows, nowPlaying
  case show(PodcastShow)
}

/// The app's pages. It opens on Home, whose Back button leads to the others.
struct RootScreen: View {
  @Environment(WatchModel.self) private var model

  var body: some View {
    @Bindable var model = model
    NavigationStack(path: $model.path) {
      List {
        row("Home", icon: "house", page: .home)
        row("Library", icon: "square.stack", page: .library)
        row("Search", icon: "magnifyingglass", page: .search)
      }
      .navigationTitle("Podvelin")
      .toolbar { nowPlayingButton }
      .navigationDestination(for: WatchPage.self) { page in
        if page == .nowPlaying {
          NowPlayingView()
        } else {
          content(of: page).toolbar { nowPlayingButton }
        }
      }
    }
    .alert(
      model.player.errorMessage ?? "", isPresented: .constant(model.player.errorMessage != nil)
    ) {
      Button("OK") { model.player.dismissError() }
    }
  }

  @ViewBuilder
  private func content(of page: WatchPage) -> some View {
    let shelf = model.shelf
    switch page {
    case .home:
      EpisodeCards(
        title: "Home", episodes: shelf.home,
        empty: "Follow a show or play an episode in Podvelin on your iPhone."
      ) {
        if let date = shelf.updatedAt {
          TimelineView(.everyMinute) { _ in
            Text("Updated \(date.formatted(.relative(presentation: .numeric, unitsStyle: .narrow)))")
          }
          .font(.caption2)
          .foregroundStyle(.secondary)
        }
      }
    case .library:
      List {
        Section {
          row("Up Next", icon: "list.bullet", page: .upNext)
          row("Saved", icon: "bookmark", page: .saved)
          row("Downloaded", icon: "arrow.down.circle", page: .downloaded)
          row("Latest Episodes", icon: "clock", page: .latest)
          row("Shows", icon: "square.grid.2x2", page: .shows)
        } header: {
          PageTitle("Library").textCase(nil)
        }
      }
    case .upNext:
      EpisodeCards(title: "Up Next", episodes: shelf.upNext, empty: "Nothing is queued.")
    case .saved:
      EpisodeCards(title: "Saved", episodes: shelf.saved, empty: "No saved episodes.")
    case .downloaded:
      EpisodeCards(
        title: "Downloaded", episodes: model.downloaded, empty: "No episodes on this watch.")
    case .latest:
      EpisodeCards(title: "Latest", episodes: shelf.latest, empty: "No episodes yet.")
    case .shows:
      List {
        Section {
          ForEach(shelf.shows) { ShowRow(show: $0.show) }
          if shelf.shows.isEmpty {
            Text("No followed shows.").foregroundStyle(.secondary)
          }
        } header: {
          PageTitle("Shows").textCase(nil)
        }
      }
    case .search:
      SearchScreen()
    case .show(let show):
      ShowScreen(show: show)
    case .nowPlaying:
      EmptyView()
    }
  }

  private func row(_ title: LocalizedStringKey, icon: String, page: WatchPage) -> some View {
    NavigationLink(value: page) {
      Label {
        Text(title)
      } icon: {
        Image(systemName: icon).foregroundStyle(.tint)
      }
      .font(.headline)
      .frame(minHeight: 48)
    }
  }

  @ToolbarContentBuilder
  private var nowPlayingButton: some ToolbarContent {
    if model.player.episode != nil {
      ToolbarItem(placement: .topBarTrailing) {
        Button {
          model.showNowPlaying()
        } label: {
          Image(systemName: "waveform").foregroundStyle(.white)
        }
        .tint(.clear)
        .overlay {
          Circle()
            .inset(by: 1)
            .trim(from: 0, to: model.player.fractionPlayed)
            .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            .rotationEffect(.degrees(-90))
            .allowsHitTesting(false)
        }
        .accessibilityLabel("Now Playing")
      }
    }
  }
}
