import Foundation
import Testing

@testable import Podvelin

struct PodcastFeedParserTests {
  private func parse(_ data: Data, stored: PodcastFeed? = nil) throws -> PodcastFeed {
    try PodcastFeedParser.parse(
      data, baseURL: Fixtures.feedURL, source: Fixtures.show, referenced: stored?.episodes ?? [])
  }

  @Test func readsShowAndEpisodeMetadata() throws {
    let feed = try parse(
      Fixtures.rss(items: [
        ("a", "First", "https://cdn.example.com/1.mp3", "Mon, 02 Nov 2026 10:00:00 +0000")
      ]))
    #expect(feed.show.title == "Example Show")
    #expect(feed.show.author == "Example Media")
    #expect(feed.show.isSerial)
    #expect(feed.show.language == "en-us")
    #expect(feed.show.artworkURL == URL(string: "https://example.com/art.jpg"))
    #expect(feed.show.websiteURL == URL(string: "https://example.com"))
    let episode = try #require(feed.episodes.first)
    #expect(episode.title == "First")
    #expect(episode.duration == 3_723)
    #expect(episode.transcriptSources.first?.mediaType == "text/vtt")
    #expect(episode.publishedAt != nil)
  }

  /// An episode without artwork of its own, or that repeats its show's, shows its show's.
  @Test func episodesWithoutTheirOwnArtworkShowTheirShows() throws {
    let rss = String(
      decoding: Fixtures.rss(items: [
        ("a", "First", "https://cdn.example.com/1.mp3", "Mon, 02 Nov 2026 10:00:00 +0000"),
        ("b", "Second", "https://cdn.example.com/2.mp3", "Mon, 02 Nov 2026 10:00:00 +0000"),
      ]), as: UTF8.self
    ).replacingOccurrences(
      of: "<title>Second</title>",
      with: #"<title>Second</title><itunes:image href="https://example.com/art.jpg"/>"#)
    let feed = try parse(Data(rss.utf8))
    #expect(feed.episodes.map(\.artworkURL) == [nil, nil])
    #expect(feed.episodes.map(\.effectiveArtworkURL) == [feed.show.artworkURL, feed.show.artworkURL])
  }

  /// A feed that names its new address moves there, as after a permanent redirect.
  @Test func followsTheFeedsNewAddress() throws {
    let rss = String(
      decoding: Fixtures.rss(items: [
        ("a", "First", "https://cdn.example.com/1.mp3", "Mon, 02 Nov 2026 10:00:00 +0000")
      ]), as: UTF8.self)
    #expect(try parse(Data(rss.utf8)).show.feedURL == Fixtures.show.feedURL)
    let moved = rss.replacingOccurrences(
      of: "<title>Example Show</title>",
      with: "<title>Example Show</title>\n<itunes:new-feed-url> http://new.example.com/feed.xml "
        + "</itunes:new-feed-url>")
    #expect(
      try parse(Data(moved.utf8)).show.feedURL == URL(string: "https://new.example.com/feed.xml"))
    // As older feeds spell the namespace.
    let spelled = moved.replacingOccurrences(
      of: "http://www.itunes.com/dtds/podcast-1.0.dtd",
      with: "http://www.itunes.com/DTDs/PodCast-1.0.dtd")
    #expect(spelled != moved)
    #expect(
      try parse(Data(spelled.utf8)).show.feedURL == URL(string: "https://new.example.com/feed.xml"))
  }

  /// A feed's images, and the one its artwork comes from.
  private static let coverArtCases: [(images: String, expected: String)] = [
    (
      #"<itunes:image href="https://example.com/art.jpg"/>"#
        + #"<podcast:image href="https://example.com/banner.jpg" aspect-ratio="16/9" purpose="banner"/>"#,
      "art.jpg"
    ),
    (
      #"<podcast:image href="https://example.com/banner.jpg" aspect-ratio="4/1"/>"#
        + #"<podcast:image href="https://example.com/cover.jpg" aspect-ratio="1/1" purpose="Artwork social"/>"#,
      "cover.jpg"
    ),
    (
      #"<podcast:image href="https://example.com/social.jpg" purpose="social"/>"#
        + #"<podcast:image href="https://example.com/cover.jpg"/>"#,
      "cover.jpg"
    ),
    (
      #"<image><url>https://example.com/rss.jpg</url></image>"#
        + #"<podcast:image href="https://example.com/cover.jpg" width="1400" height="1400"/>"#,
      "cover.jpg"
    ),
    (
      #"<podcast:image href="https://example.com/wide.jpg" width="1920" height="1080"/>"#
        + #"<image><url>https://example.com/rss.jpg</url></image>"#,
      "rss.jpg"
    ),
  ]

  /// Apple's artwork is the cover. A Podcasting 2.0 image stands in for it only when it's
  /// square cover art, and an RSS image only when there's neither.
  @Test(arguments: coverArtCases)
  func choosesSquareCoverArt(_ images: String, _ expected: String) throws {
    let rss = String(
      decoding: Fixtures.rss(items: [
        ("a", "First", "https://cdn.example.com/1.mp3", "Mon, 02 Nov 2026 10:00:00 +0000")
      ]), as: UTF8.self
    ).replacingOccurrences(
      of: #"<itunes:image href="https://example.com/art.jpg"/>"#, with: images)
    #expect(try parse(Data(rss.utf8)).show.artworkURL?.lastPathComponent == expected)
  }

  /// An episode's own artwork isn't replaced by a Podcasting 2.0 image made for sharing.
  @Test func keepsAnEpisodesSquareArtwork() throws {
    let rss = String(
      decoding: Fixtures.rss(items: [
        ("a", "First", "https://cdn.example.com/1.mp3", "Mon, 02 Nov 2026 10:00:00 +0000")
      ]), as: UTF8.self
    ).replacingOccurrences(
      of: "<title>First</title>",
      with: #"<title>First</title><itunes:image href="https://example.com/episode.jpg"/>"#
        + #"<podcast:image href="https://example.com/share.jpg" aspect-ratio="1.91/1" purpose="social"/>"#
    )
    #expect(
      try parse(Data(rss.utf8)).episodes.first?.artworkURL?.lastPathComponent == "episode.jpg")
  }

  @Test func readsSeasonsNumbersAndTypes() throws {
    let rss = String(
      decoding: Fixtures.rss(items: [
        ("a", "First", "https://cdn.example.com/1.mp3", "Mon, 02 Nov 2026 10:00:00 +0000"),
        ("b", "Second", "https://cdn.example.com/2.mp3", "Mon, 02 Nov 2026 10:00:00 +0000"),
      ]), as: UTF8.self)
    let numbered = rss.replacingOccurrences(
      of: "<title>First</title>",
      with: "<title>First</title><itunes:season>2</itunes:season><itunes:episode>5</itunes:episode>"
        + "<itunes:episodeType>Bonus</itunes:episodeType>"
    ).replacingOccurrences(
      of: "<title>Second</title>", with: "<title>Second</title><itunes:episode>0</itunes:episode>")
    let episodes = try parse(Data(numbered.utf8)).episodes
    #expect(episodes.map(\.season) == [2, nil])
    #expect(episodes.map(\.episodeNumber) == [5, nil])
    #expect(episodes.map(\.kind) == [.bonus, nil])
  }

  @Test(arguments: [
    ("Mon, 02 Nov 2026 10:00:00 EST", "2026-11-02T15:00:00Z"),
    ("Mon, 02 Nov 2026 10:00:00 PDT", "2026-11-02T17:00:00Z"),
    ("2 Nov 2026 10:00 GMT", "2026-11-02T10:00:00Z"),
    ("Mon, 02 Nov 2026 10:00:00 -0500 (EST)", "2026-11-02T15:00:00Z"),
    ("2026-11-02T10:00:00.5Z", "2026-11-02T10:00:00Z"),
    ("Mon, 15 Jun 2026 10:00:00 BST", "2026-06-15T09:00:00Z"),
    ("Mon, 02 Nov 2026 10:00:00 CET", "2026-11-02T09:00:00Z"),
    ("Mon, 02 Nov 2026 10:00:00 JST", "2026-11-02T01:00:00Z"),
    ("Mon, 02 Nov 2026 10:00:00", "2026-11-02T10:00:00Z"),
  ])
  func readsPublicationDates(_ value: String, _ expected: String) throws {
    let feed = try parse(
      Fixtures.rss(items: [("a", "First", "https://cdn.example.com/1.mp3", value)]))
    let published = try #require(feed.episodes.first?.publishedAt)
    #expect(published.formatted(.iso8601) == expected)
  }

  @Test func keepsIdentityWhenTheEnclosureURLRotates() throws {
    let first = try parse(
      Fixtures.rss(items: [
        (
          "guid-1", "Episode", "https://cdn.example.com/a.mp3?token=1",
          "Mon, 02 Nov 2026 10:00:00 +0000"
        )
      ]))
    let refreshed = try parse(
      Fixtures.rss(items: [
        (
          "guid-1", "Episode", "https://cdn.example.com/a.mp3?token=2",
          "Mon, 02 Nov 2026 10:00:00 +0000"
        )
      ]), stored: first)
    #expect(refreshed.episodes.first?.id == first.episodes.first?.id)
    #expect(refreshed.episodes.first?.audioURL.query == "token=2")
  }

  @Test func separatesEpisodesThatShareAGUID() throws {
    let feed = try parse(
      Fixtures.rss(items: [
        ("dup", "One", "https://cdn.example.com/1.mp3", "Mon, 02 Nov 2026 10:00:00 +0000"),
        ("dup", "Two", "https://cdn.example.com/2.mp3", "Tue, 03 Nov 2026 10:00:00 +0000"),
      ]))
    #expect(Set(feed.episodes.map(\.id)).count == 2)
  }

  @Test func rejectsDocumentsThatAreNotFeeds() {
    #expect(throws: PodcastServiceError.self) {
      try parse(Data("<html><body>Not a feed</body></html>".utf8))
    }
  }

  @Test func rejectsEntityDeclarations() {
    let data = Data(
      """
      <?xml version="1.0"?>
      <!DOCTYPE rss [<!ENTITY boom "boom">]>
      <rss><channel><title>&boom;</title></channel></rss>
      """.utf8)
    #expect(throws: PodcastServiceError.self) { try parse(data) }
  }
}
