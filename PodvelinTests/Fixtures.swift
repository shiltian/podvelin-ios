import Foundation

@testable import Podvelin

enum Fixtures {
  static let feedURL = URL(string: "https://example.com/feed.xml")!

  static let show = PodcastShow(
    id: "show", title: "Example Show", author: "Example Media", summary: "",
    feedURL: feedURL, artworkURL: nil)

  static func episode(
    _ id: String, published: Date? = nil, duration: TimeInterval? = 3_600,
    audio: String? = nil, artwork: String? = nil
  ) -> PodcastEpisode {
    PodcastEpisode(
      id: id, showID: show.id, showTitle: show.title, title: "Episode \(id)", summary: "",
      audioURL: URL(string: audio ?? "https://cdn.example.com/\(id).mp3")!,
      artworkURL: artwork.flatMap(URL.init(string:)),
      publishedAt: published, duration: duration, transcriptSources: [])
  }

  /// A journal of playing positions in a file of its own.
  static func journal() -> PlaybackJournal {
    PlaybackJournal(at: URL.temporaryDirectory.appending(path: "\(UUID().uuidString).json"))
  }

  static func date(daysAgo days: Double, from now: Date = .now) -> Date {
    now.addingTimeInterval(-days * 86_400)
  }

  static func rss(items: [(guid: String?, title: String, url: String, date: String)]) -> Data {
    let entries = items.map { item in
      """
      <item>
        <title>\(item.title)</title>
        \(item.guid.map { "<guid isPermaLink=\"false\">\($0)</guid>" } ?? "")
        <pubDate>\(item.date)</pubDate>
        <itunes:duration>1:02:03</itunes:duration>
        <enclosure url="\(item.url)" type="audio/mpeg" length="1"/>
        <podcast:transcript url="https://example.com/\(item.title).vtt" type="text/vtt"/>
      </item>
      """
    }.joined(separator: "\n")
    return Data(
      """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"
        xmlns:podcast="https://podcastindex.org/namespace/1.0">
        <channel>
          <title>Example Show</title>
          <itunes:author>Example Media</itunes:author>
          <itunes:type>serial</itunes:type>
          <language>en-us</language>
          <link>https://example.com</link>
          <itunes:image href="https://example.com/art.jpg"/>
          \(entries)
        </channel>
      </rss>
      """.utf8)
  }
}

extension PodcastFeed {
  func episodes(in order: EpisodeOrder) -> [PodcastEpisode] {
    order.arrange(episodes, date: \.publishedAt, identifier: \.id)
  }
}
