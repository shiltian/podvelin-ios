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

  @Test func importsTheEarlierLibraryOnceAndKeepsABackup() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let locations = LegacyImport.Locations(
      library: root.appending(path: "Library.json"),
      playback: root.appending(path: "Playback/state.json"),
      playbackCheckpoint: root.appending(path: "Playback/checkpoint.json"),
      downloads: root.appending(path: "Downloads/downloads.json"),
      identities: root.appending(path: "CatalogIdentities.json"),
      catalogIndex: root.appending(path: "Caches/Catalog.json"),
      catalogEntries: root.appending(path: "Caches"))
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
}
