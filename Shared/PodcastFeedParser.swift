import Foundation

final class PodcastFeedParser: NSObject, XMLParserDelegate {
  private static let podcastNamespaces: Set<String> = [
    "https://podcastindex.org/namespace/1.0",
    "https://github.com/Podcastindex-org/podcast-namespace/blob/main/docs/1.0.md",
  ]
  private static let feedFields: Set<String> = [
    "title", "description", "summary", "subtitle", "author", "creator", "language", "link", "type",
    "logo", "icon", "managingeditor", "new-feed-url",
  ]
  private static let episodeFields: Set<String> = [
    "title", "description", "summary", "encoded", "content", "guid", "id", "link", "pubdate",
    "published", "date", "updated", "duration", "season", "episode", "episodetype",
  ]

  private let baseURL: URL
  private var kind: FeedKind?
  private var elements: [Element] = []
  private var show = Draft()
  private var currentEpisode: Draft?
  private var episodes: [Draft] = []
  private var alternateType: String?
  private var failure: PodcastServiceError?
  private let dates = FeedDates()

  private init(baseURL: URL) {
    self.baseURL = baseURL
  }

  static func parse(
    _ data: Data, baseURL: URL, source: PodcastShow, referenced: [PodcastEpisode] = []
  ) throws -> PodcastFeed {
    let delegate = PodcastFeedParser(baseURL: baseURL)
    let parser = delegate.configuredParser(data)
    guard parser.parse(), delegate.failure == nil else { throw delegate.failure ?? .invalidFeed }
    return try delegate.build(source: source, referenced: referenced)
  }

  private func configuredParser(_ data: Data) -> XMLParser {
    let parser = XMLParser(data: data)
    parser.delegate = self
    parser.shouldProcessNamespaces = true
    parser.shouldResolveExternalEntities = false
    parser.externalEntityResolvingPolicy = .never
    return parser
  }

  func parser(
    _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
    qualifiedName: String?, attributes: [String: String]
  ) {
    guard elements.count < 48 else { return abort(parser, with: .feedTooLarge) }
    let name = elementName.lowercased()
    if elements.isEmpty {
      guard let kind = FeedKind(root: name) else { return abort(parser, with: .invalidFeed) }
      self.kind = kind
    }

    let parentBase = elements.last?.baseURL ?? baseURL
    let elementBase = PodcastURL.https(attributes["xml:base"], relativeTo: parentBase) ?? parentBase
    let position = position(of: name)
    let element = Element(
      name: name, namespace: namespaceURI, baseURL: elementBase, position: position,
      capturesText: capturesText(name, at: position))

    if position == .entry {
      guard episodes.count < 10_000 else { return abort(parser, with: .feedTooLarge) }
      currentEpisode = Draft()
    } else if position == .showField {
      show.readAttributes(attributes, for: element)
    } else if position == .episodeField {
      currentEpisode?.readAttributes(attributes, for: element)
      if name == "alternateenclosure", element.isPodcastTag {
        alternateType = attributes["type"]
      }
    } else if position == .alternateSource, element.isPodcastTag, let alternateType {
      if let enclosure = Enclosure(
        url: attributes["uri"], type: alternateType, baseURL: elementBase)
      {
        currentEpisode?.alternateMedia.append(enclosure)
      }
    }
    elements.append(element)
  }

  func parser(
    _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
    qualifiedName: String?
  ) {
    guard let element = elements.popLast() else { return }
    switch element.position {
    case .entry:
      if let currentEpisode { episodes.append(currentEpisode) }
      currentEpisode = nil
    case .showField, .showImage, .showAuthor:
      show.readText(for: element)
    case .episodeField:
      currentEpisode?.readText(for: element)
      if element.name == "alternateenclosure" { alternateType = nil }
    case .other, .alternateSource:
      if elements.last?.capturesText == true {
        appendText(element.text)
        if ["p", "div", "br", "li"].contains(element.name) { appendText("\n") }
      }
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) { appendText(string) }

  func parser(_ parser: XMLParser, foundCDATA data: Data) {
    appendText(String(decoding: data, as: UTF8.self))
  }

  func parser(
    _ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?
  ) {
    abort(parser, with: .invalidFeed)
  }

  func parser(
    _ parser: XMLParser, foundExternalEntityDeclarationWithName name: String,
    publicID: String?, systemID: String?
  ) {
    abort(parser, with: .invalidFeed)
  }

  private func abort(_ parser: XMLParser, with error: PodcastServiceError) {
    failure = error
    parser.abortParsing()
  }

  private func position(of name: String) -> Position {
    guard let kind else { return .other }
    let parent = elements.last?.name
    let depth = elements.count
    if depth == kind.entryDepth, name == kind.entryName,
      parent == (kind == .rss ? "channel" : kind.rootName)
    {
      return .entry
    }
    if depth == kind.entryDepth + 1, parent == kind.entryName, currentEpisode != nil {
      return .episodeField
    }
    if depth == kind.entryDepth + 2, name == "source", parent == "alternateenclosure",
      currentEpisode != nil
    {
      return .alternateSource
    }
    if depth == kind.showDepth, parent == (kind == .atom ? "feed" : "channel") {
      return .showField
    }
    guard depth == kind.showDepth + 1, elements.last?.position == .showField else { return .other }
    if parent == "image", name == "url" { return .showImage }
    if parent == "author", name == "name" { return .showAuthor }
    return .other
  }

  private func capturesText(_ name: String, at position: Position) -> Bool {
    switch position {
    case .showField: Self.feedFields.contains(name)
    case .episodeField: Self.episodeFields.contains(name)
    case .showAuthor, .showImage: true
    case .other: elements.last?.capturesText == true
    case .entry, .alternateSource: false
    }
  }

  /// The most text kept of an element, in bytes. Notes full of links can take tens of thousands.
  private static let textLimit = 128_000
  /// The most characters of a show's or episode's plain summary.
  private static let summaryLimit = 8_000

  private func appendText(_ string: String) {
    guard let index = elements.indices.last, elements[index].capturesText else { return }
    let remaining = Self.textLimit - elements[index].text.utf8.count
    if remaining > 0 {
      elements[index].text += String(decoding: string.utf8.prefix(remaining), as: UTF8.self)
    }
  }

  private func build(source: PodcastShow, referenced: [PodcastEpisode])
    throws -> PodcastFeed
  {
    let title = HTMLText.plain(show.text("title"), limit: 320)
    guard !title.isEmpty else { throw PodcastServiceError.invalidFeed }
    let author = HTMLText.plain(show.text("author", "creator"), limit: 320)
    let language = show.text("language")
    let resultShow = PodcastShow(
      id: source.id, title: title, author: author.isEmpty ? source.author : author,
      summary: HTMLText.plain(
        show.text("description", "summary", "subtitle"), limit: Self.summaryLimit),
      feedURL: show.movedFeedURL ?? source.feedURL,
      artworkURL: show.artworkURL ?? source.artworkURL,
      websiteURL: show.websiteURL ?? source.websiteURL, directoryID: source.directoryID,
      isSerial: show.text("type").lowercased() == "serial",
      language: language.isEmpty ? nil : language)

    let candidates = episodes.compactMap { draft -> Candidate? in
      guard let media = draft.preferredMedia else { return nil }
      guard
        let identity = PodcastEpisode.publisherIdentity(
          guid: draft.text("guid", "id"), mediaURL: media.url)
      else { return nil }
      let title = HTMLText.plain(draft.text("title"), limit: 320)
      return Candidate(
        draft: draft, media: media, identity: identity,
        title: title.isEmpty ? "Untitled Episode" : title,
        date: dates.parse(draft.text("pubdate", "published", "date", "updated")))
    }
    let groups = Dictionary(grouping: candidates, by: \.identity)
    let previousByIdentity = Dictionary(grouping: referenced, by: \.publisherIdentity)
    var usedIDs = Set<String>()
    let resultEpisodes = candidates.compactMap { candidate -> PodcastEpisode? in
      let siblings = groups[candidate.identity] ?? []
      let earlier = previousByIdentity[candidate.identity] ?? []
      let id = candidate.id(in: resultShow, siblings: siblings, previous: earlier)
      guard usedIDs.insert(id).inserted else { return nil }
      let notes = candidate.draft.text("encoded", "description", "summary", "content")
      let summary = HTMLText.plain(notes, limit: Self.summaryLimit)
      return PodcastEpisode(
        id: id, showID: resultShow.id, showTitle: resultShow.title, title: candidate.title,
        summary: summary,
        audioURL: candidate.media.url,
        // Artwork the episode repeats from its show isn't its own, so it follows the show's.
        artworkURL: candidate.draft.artworkURL.flatMap { $0 == resultShow.artworkURL ? nil : $0 },
        publishedAt: candidate.date, duration: Self.duration(candidate.draft.text("duration")),
        transcriptSources: candidate.draft.transcripts.map { transcript in
          EpisodeTranscriptSource(
            url: transcript.url, mediaType: transcript.mediaType,
            language: transcript.language ?? resultShow.language)
        },
        websiteURL: candidate.draft.websiteURL, isVideo: candidate.media.isVideo,
        audioMediaType: candidate.media.type, publisherIdentity: candidate.identity,
        // Without links, a summary that has them whole does.
        notes: HTMLText.mayHaveLinks(notes) || summary.count == Self.summaryLimit
          ? HTMLText.markdown(notes) : nil,
        season: Self.number(candidate.draft.text("season")),
        episodeNumber: Self.number(candidate.draft.text("episode")),
        kind: EpisodeKind(rawValue: candidate.draft.text("episodetype").lowercased()),
        showArtworkURL: resultShow.artworkURL)
    }
    return PodcastFeed(show: resultShow, episodes: resultEpisodes)
  }

  /// A season or episode number, which counts from 1.
  private static func number(_ source: String) -> Int? {
    Int(source).flatMap { $0 > 0 ? $0 : nil }
  }

  private static func duration(_ source: String) -> TimeInterval? {
    let parts = source.split(separator: ":", omittingEmptySubsequences: false)
    guard (1...3).contains(parts.count), let seconds = parts.last.flatMap({ Double($0) }),
      seconds.isFinite, seconds >= 0
    else { return nil }
    var prefix = 0.0
    for part in parts.dropLast() {
      guard let value = Int(part), value >= 0 else { return nil }
      prefix = prefix * 60 + Double(value)
    }
    let result = prefix * 60 + seconds
    return result.isFinite && result > 0 ? result : nil
  }

  private struct Candidate {
    let draft: Draft
    let media: Enclosure
    let identity: String
    let title: String
    let date: Date?

    func id(in show: PodcastShow, siblings: [Self], previous: [PodcastEpisode]) -> PodcastEpisode.ID
    {
      if let match = previous.first(where: { $0.audioURL == media.url }) { return match.id }
      if siblings.lazy.filter({ $0.title == title && $0.date == date }).prefix(2).count == 1 {
        // A sibling's exact enclosure match takes precedence over title and date.
        let siblingURLs = Set(siblings.map(\.media.url))
        let claimed = Set(previous.lazy.filter { siblingURLs.contains($0.audioURL) }.map(\.id))
        let matches = Set(
          previous.lazy.filter {
            $0.title == title && $0.publishedAt == date && !claimed.contains($0.id)
          }.map(\.id))
        if matches.count == 1, let match = matches.first { return match }
      }
      if siblings.count == 1, let match = previous.first,
        previous.allSatisfy({ $0.id == match.id })
      {
        return match.id
      }
      let seed = "\(show.id):\(identity)"
      let collision = siblings.count > 1 || !previous.isEmpty
      return PodcastURL.digest(collision ? "\(seed):\(media.url.absoluteString)" : seed)
    }
  }

  private struct Draft {
    var fields: [String: String] = [:]
    /// Apple's artwork, which is square.
    private var iTunesArtworkURL: URL?
    /// A Podcasting 2.0 image that is square cover art.
    private var coverImageURL: URL?
    /// An RSS or Atom image, which can be small or not square.
    private var feedImageURL: URL?
    var websiteURL: URL?
    /// The address a publisher moved the feed to. The show loads from there from now on, as
    /// after a permanent redirect.
    var movedFeedURL: URL?
    var media: [Enclosure] = []
    var alternateMedia: [Enclosure] = []
    var transcripts: [EpisodeTranscriptSource] = []

    var preferredMedia: Enclosure? {
      media.first { !$0.isVideo } ?? media.first ?? alternateMedia.first
    }

    func text(_ keys: String...) -> String { keys.lazy.compactMap { fields[$0] }.first ?? "" }

    /// The artwork the feed names, from the most reliable kind of image it lists.
    var artworkURL: URL? { iTunesArtworkURL ?? coverImageURL ?? feedImageURL }

    mutating func readAttributes(_ attributes: [String: String], for element: Element) {
      switch element.name {
      case "enclosure":
        if let audio = Enclosure(
          url: attributes["url"], type: attributes["type"], baseURL: element.baseURL)
        {
          media.append(audio)
        }
      case "link":
        let relation = attributes["rel"]?.lowercased() ?? "alternate"
        if relation == "enclosure",
          let audio = Enclosure(
            url: attributes["href"], type: attributes["type"], baseURL: element.baseURL)
        {
          media.append(audio)
        } else if relation == "alternate" {
          websiteURL = websiteURL ?? element.url(attributes["href"])
        }
      case "image" where element.isITunesTag:
        iTunesArtworkURL =
          iTunesArtworkURL ?? element.url(attributes["href"]) ?? element.url(attributes["url"])
      case "image" where element.isPodcastTag && Self.isCoverArt(attributes):
        coverImageURL = coverImageURL ?? element.url(attributes["href"])
      case "transcript" where element.isPodcastTag:
        if let url = element.url(attributes["url"]),
          let type = attributes["type"]?.trimmingCharacters(in: .whitespacesAndNewlines),
          !type.isEmpty
        {
          let transcript = EpisodeTranscriptSource(
            url: url, mediaType: type, language: attributes["language"])
          if !transcripts.contains(transcript) { transcripts.append(transcript) }
        }
      default:
        break
      }
    }

    mutating func readText(for element: Element) {
      let text = element.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty else { return }
      switch element.name {
      case "link": websiteURL = websiteURL ?? element.url(text)
      case "url" where element.position == .showImage, "logo", "icon":
        feedImageURL = feedImageURL ?? element.url(text)
      case "name" where element.position == .showAuthor:
        fields["author"] = fields["author"] ?? text
      case "new-feed-url" where element.isITunesTag:
        movedFeedURL = movedFeedURL ?? element.url(text)
      default:
        fields[element.name] = fields[element.name] ?? text
      }
    }

    /// Whether a Podcasting 2.0 image is cover art: meant as artwork if it says what it's for,
    /// and square, which the namespace takes an image to be unless it says otherwise.
    private static func isCoverArt(_ attributes: [String: String]) -> Bool {
      let purposes = attributes["purpose"]?.lowercased().split(whereSeparator: \.isWhitespace)
      guard purposes.map({ $0.isEmpty || $0.contains("artwork") }) ?? true else { return false }
      if let ratio = attributes["aspect-ratio"] {
        // Written as in CSS, such as 1/1 or 16/9.
        let terms = ratio.split(whereSeparator: { "/:".contains($0) }).map {
          Double($0.trimmingCharacters(in: .whitespaces))
        }
        return terms.count == 2 && terms[0] != nil && terms[0] == terms[1]
          || terms.count == 1 && terms[0] == 1
      }
      if let width = attributes["width"].flatMap(Int.init),
        let height = attributes["height"].flatMap(Int.init)
      {
        return width == height
      }
      return true
    }
  }

  private struct Enclosure {
    private static let playlistTypes: Set<String> = [
      "application/vnd.apple.mpegurl", "application/x-mpegurl",
    ]
    private static let mediaExtensions: Set<String> = [
      "aac", "aif", "aiff", "caf", "m4a", "m4b", "m4v", "mov", "mp3", "mp4", "m3u8", "wav",
    ]

    let url: URL
    let type: String?

    var isVideo: Bool {
      type?.hasPrefix("video/") == true || ["m4v", "mov"].contains(url.pathExtension.lowercased())
    }

    init?(url raw: String?, type rawType: String?, baseURL: URL) {
      guard let url = PodcastURL.https(raw, relativeTo: baseURL) else { return nil }
      let type = rawType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces)
        .lowercased()
      if let type,
        !(type.hasPrefix("audio/") || type.hasPrefix("video/") || Self.playlistTypes.contains(type)
          || type == "application/octet-stream"
          || Self.mediaExtensions.contains(url.pathExtension.lowercased()))
      {
        return nil
      }
      self.url = url
      self.type = type
    }
  }

  private struct Element {
    let name: String
    let namespace: String?
    let baseURL: URL
    let position: Position
    let capturesText: Bool
    var text = ""

    var isPodcastTag: Bool {
      namespace.map { PodcastFeedParser.podcastNamespaces.contains($0) } == true
    }
    /// Feeds spell the iTunes namespace's address in more than one way, as Apple's own
    /// older examples did with DTDs/PodCast-1.0.dtd.
    var isITunesTag: Bool {
      namespace?.lowercased().hasSuffix("://www.itunes.com/dtds/podcast-1.0.dtd") == true
    }
    func url(_ value: String?) -> URL? { PodcastURL.https(value, relativeTo: baseURL) }
  }

  private enum Position {
    case entry, showField, episodeField, showImage, showAuthor, alternateSource, other
  }

  private enum FeedKind: String {
    case rss, rdf
    case atom = "feed"

    init?(root: String) { self.init(rawValue: root) }

    var rootName: String { rawValue }
    var showDepth: Int { self == .atom ? 1 : 2 }
    var entryDepth: Int { self == .rss ? 2 : 1 }
    var entryName: String { self == .atom ? "entry" : "item" }
  }
}

private struct FeedDates {
  private let iso = ISO8601DateFormatter()
  private let fractionalISO: ISO8601DateFormatter = {
    let parser = ISO8601DateFormatter()
    parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return parser
  }()
  /// RFC 822 dates. `zzz` reads zone names such as EST as well as numeric offsets.
  private let rss = [
    "EEE, d MMM yyyy HH:mm:ss zzz", "d MMM yyyy HH:mm:ss zzz",
    "EEE, d MMM yyyy HH:mm zzz", "d MMM yyyy HH:mm zzz",
  ].map { format in
    let parser = DateFormatter()
    parser.locale = Locale(identifier: "en_US_POSIX")
    parser.dateFormat = format
    return parser
  }
  /// RFC 822 dates without their zone, read as GMT.
  private let zoneless = [
    "EEE, d MMM yyyy HH:mm:ss", "d MMM yyyy HH:mm:ss", "EEE, d MMM yyyy HH:mm", "d MMM yyyy HH:mm",
  ].map { format in
    let parser = DateFormatter()
    parser.locale = Locale(identifier: "en_US_POSIX")
    parser.timeZone = .gmt
    parser.dateFormat = format
    return parser
  }

  func parse(_ value: String) -> Date? {
    guard !value.isEmpty else { return nil }
    if let date = iso.date(from: value) ?? fractionalISO.date(from: value) { return date }
    let date = value.components(separatedBy: " (")[0]
    if let parsed = rss.lazy.compactMap({ $0.date(from: date) }).first { return parsed }
    // Zone names `zzz` doesn't read, such as BST or CET, are read in the zone they name. A
    // date without a zone, or with a name nothing knows, is read as GMT.
    var words = date.split(separator: " ")
    var zone: TimeZone?
    if let last = words.last, last.allSatisfy(\.isLetter) {
      zone = TimeZone(abbreviation: last.uppercased())
      words.removeLast()
    }
    let local = words.joined(separator: " ")
    guard let gmt = zoneless.lazy.compactMap({ $0.date(from: local) }).first else { return nil }
    return gmt.addingTimeInterval(-Double(zone?.secondsFromGMT(for: gmt) ?? 0))
  }
}
