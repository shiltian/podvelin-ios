import Foundation
import SwiftData
import Testing

@testable import Podvelin

@MainActor
struct LegacyImportTests {
  private let playlistID = UUID()
  private let itemID = UUID()
  private let revision = UUID()

  private func write(_ json: String, to url: URL) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(json.utf8).write(to: url)
  }

  private func episodeJSON(_ id: String, show: String) -> String {
    """
    {"id":"\(id)","showID":"\(show)","showTitle":"Show \(show)","title":"Episode \(id)",
     "summary":"","audioURL":"https://cdn.example.com/\(id).mp3","transcriptSources":[],
     "isVideo":false}
    """
  }

  private func temporaryLocations() -> LegacyImport.Locations {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    return LegacyImport.Locations(
      library: root.appending(path: "Library.json"),
      playback: root.appending(path: "Playback/state.json"),
      playbackCheckpoint: root.appending(path: "Playback/checkpoint.json"),
      downloads: root.appending(path: "Downloads/downloads.json"),
      identities: root.appending(path: "CatalogIdentities.json"),
      catalogIndex: root.appending(path: "Caches/Catalog.json"),
      catalogEntries: root.appending(path: "Caches"))
  }

  @Test func importsTheEarlierLibraryOnceAndKeepsABackup() throws {
    let locations = temporaryLocations()
    try write(
      """
      {"version":1,
       "shows":{"s1":{"id":"s1","title":"Show s1","author":"A","summary":"",
                      "feedURL":"https://example.com/1.xml","isSerial":false}},
       "followedShowIDs":["s1"],
       "episodes":{"e1":\(episodeJSON("e1", show: "s1")),"e2":\(episodeJSON("e2", show: "s2"))},
       "savedEpisodeIDs":["e2"],
       "playlists":[{"id":"\(playlistID)","name":"Mix",
                     "items":[{"id":"\(itemID)","episodeID":"e1"}],
                     "orders":{"display":"manual","playback":"manual"}}],
       "showOrders":{"s1":{"display":"oldest"}},
       "defaultPlaylistOrders":{"display":"manual","playback":"manual"}}
      """, to: locations.library)
    try write(
      """
      {"version":1,"revision":"\(revision)",
       "state":{"active":{"show":{"_0":"s1"}},
                "contexts":[{"show":{"_0":"s1"}},
                            {"current":{"id":"e1","episodeID":"e1"},
                             "anchor":{"id":"e1","episodeID":"e1"},"position":10,"updatedAt":0,
                             "inserted":[],"upcoming":[],"omitted":[]}],
                "episodes":{},
                "history":{"e1":{"updatedAt":0,"isPlayed":false,"position":0,
                                 "latestProgress":{"position":42}}},
                "defaultGain":0,"rate":1,"showGains":{"s1":3},"showRates":{"s1":1.5}}}
      """, to: locations.playback)
    try write(
      """
      {"revision":"\(revision)","context":{"show":{"_0":"s1"}},"occurrence":"e1",
       "position":42,"date":5}
      """, to: locations.playbackCheckpoint)
    try write(
      """
      {"version":1,
       "shows":{"s2":{"id":"s2","title":"Show s2","author":"B","summary":"",
                      "feedURL":"https://example.com/2.xml","isSerial":false}},
       "fetchedAt":{}}
      """, to: locations.catalogIndex)

    let container = try PodvelinStore.makeContainer(inMemory: true)
    let context = container.mainContext
    let defaults = UserDefaults(suiteName: "PodvelinTests.\(UUID().uuidString)")!
    let preferences = AppPreferences(defaults: defaults)
    LegacyImport.run(into: context, preferences: preferences, from: locations)

    let shows = try context.fetch(FetchDescriptor<Show>(sortBy: [SortDescriptor(\.id)]))
    #expect(shows.map(\.id) == ["s1", "s2"])
    #expect(shows[0].isFollowed && !shows[1].isFollowed)
    #expect(shows[0].displayOrder == .oldest)
    #expect(shows[0].playbackRate == 1.5 && shows[0].gain == 3)
    let episodes = try context.fetch(FetchDescriptor<Episode>(sortBy: [SortDescriptor(\.id)]))
    #expect(episodes.map(\.id) == ["e1", "e2"])
    #expect(episodes[0].progress == 42)
    #expect(episodes[1].isSaved && episodes[1].showTitle == "Show s2")
    let playlist = try #require(try context.fetch(FetchDescriptor<Playlist>()).first)
    #expect(playlist.id == playlistID && playlist.items.first?.episode?.id == "e1")
    let queue = PlaybackQueue(context: context)
    #expect(queue.activeContext == .show("s1"))
    #expect(queue.resumePoint(for: .show("s1"))?.position == 42)
    #expect(!FileManager.default.fileExists(atPath: locations.library.path))
    #expect(
      FileManager.default.fileExists(
        atPath: locations.library.appendingPathExtension("imported").path))

    // A second launch finds nothing left to import.
    LegacyImport.run(into: context, preferences: preferences, from: locations)
    #expect(try context.fetchCount(FetchDescriptor<Show>()) == 2)
  }

  /// The feed cache can be purged, but the recorded feed addresses can't. Followed shows
  /// bring their cached episodes, and other shows keep a real feed address to refresh from.
  @Test func importsCachedEpisodesAndRecordedFeedAddresses() async throws {
    let locations = temporaryLocations()
    try write(
      """
      {"version":1,
       "shows":{"s1":{"id":"s1","title":"Show s1","author":"A","summary":"",
                      "feedURL":"https://example.com/1.xml","isSerial":false}},
       "followedShowIDs":["s1"],
       "episodes":{"e8":\(episodeJSON("e8", show: "s8")),"e9":\(episodeJSON("e9", show: "s9"))},
       "savedEpisodeIDs":["e8","e9"]}
      """, to: locations.library)
    try write(
      """
      {"version":1,"aliases":{},"locations":{"s9":"https://example.com/9.xml"}}
      """, to: locations.identities)
    try write(
      """
      {"version":1,"fetchedAt":0,
       "feed":{"show":{"id":"s1","title":"Show s1","author":"A","summary":"Cached",
                       "feedURL":"https://example.com/1.xml","isSerial":false},
               "episodes":[\(episodeJSON("e1", show: "s1")),\(episodeJSON("e2", show: "s1"))]}}
      """, to: locations.catalogEntries.appending(path: PodcastURL.digest("s1") + ".json"))

    let container = try PodvelinStore.makeContainer(inMemory: true)
    let defaults = UserDefaults(suiteName: "PodvelinTests.\(UUID().uuidString)")!
    LegacyImport.run(
      into: container.mainContext, preferences: AppPreferences(defaults: defaults),
      from: locations)

    let shows = try container.mainContext.fetch(
      FetchDescriptor<Show>(sortBy: [SortDescriptor(\.id)]))
    #expect(shows.map(\.id) == ["s1", "s8", "s9"])
    #expect(shows[0].listedEpisodes.map(\.id).sorted() == ["e1", "e2"])
    #expect(shows[0].summary == "Cached")
    #expect(shows[2].feedURL.absoluteString == "https://example.com/9.xml")

    // Nothing recorded the feed of s8, so Search supplies it.
    let directory = PodcastShow(
      id: "s8", title: "Show s8", author: "", summary: "",
      feedURL: URL(string: "https://example.com/8.xml")!, artworkURL: nil)
    let resolved = await CatalogStore(modelContainer: container).resolved(directory)
    #expect(resolved.feedURL == directory.feedURL)
  }
}
