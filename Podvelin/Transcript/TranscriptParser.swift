import Foundation

enum TranscriptFormat: String, CaseIterable {
  case webVTT = "vtt"
  case subRip = "srt"
  case json
  case html
  case text = "txt"

  var label: String {
    switch self {
    case .webVTT: "WebVTT"
    case .subRip: "SRT"
    case .json: "JSON"
    case .html: "HTML"
    case .text: "Text"
    }
  }

  var priority: Int {
    Self.allCases.firstIndex(of: self) ?? Self.allCases.count
  }

  init?(mediaType: String?) {
    let type = mediaType?.split(separator: ";", maxSplits: 1).first?
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch type {
    case "text/vtt", "application/vtt": self = .webVTT
    case "application/srt", "application/x-subrip", "text/srt": self = .subRip
    case "application/json", "text/json": self = .json
    case "text/html", "application/xhtml+xml": self = .html
    case "text/plain": self = .text
    default: return nil
    }
  }

  static func declared(by source: EpisodeTranscriptSource) -> Self? {
    let format = Self(mediaType: source.mediaType)
    let suffix = Self(rawValue: source.url.pathExtension.lowercased())
    return format == .text ? suffix ?? format : format ?? suffix
  }
}

enum TranscriptParser {
  private typealias Passage = TranscriptDocument.Passage

  static func parse(
    _ data: Data, source: EpisodeTranscriptSource, responseType: String?
  ) throws -> TranscriptDocument {
    guard let text = decodedText(data) else { throw TranscriptError.unsupported }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw TranscriptError.empty }
    let declared = TranscriptFormat.declared(by: source)
    let received = TranscriptFormat(mediaType: responseType)
    let passages: [Passage]
    switch detectedFormat(in: trimmed) ?? declared ?? received {
    case .webVTT, .subRip:
      passages = parseCaptions(trimmed)
    case .json:
      passages = try parseJSON(trimmed)
    case .html:
      passages = parseHTML(trimmed)
    case .text:
      passages = paragraphs(in: trimmed).map { Passage(text: $0) }
    case nil:
      throw TranscriptError.unsupported
    }
    return try TranscriptDocument(origin: .publisher, language: source.language, passages: passages)
  }

  private static func decodedText(_ data: Data) -> String? {
    if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
      return String(data: data, encoding: .utf16)
    }
    guard
      let text = String(data: data, encoding: .utf8)
        ?? String(data: data, encoding: .windowsCP1252)
    else { return nil }
    return text.first == "\u{FEFF}" ? String(text.dropFirst()) : text
  }

  private static func detectedFormat(in text: String) -> TranscriptFormat? {
    let prefix = text.prefix(128).lowercased()
    if prefix.hasPrefix("webvtt") { return .webVTT }
    if prefix.hasPrefix("{") || prefix.hasPrefix("[{") { return .json }
    if prefix.hasPrefix("<"), prefix.contains(">") { return .html }
    if prefix.contains("-->") { return .subRip }
    return nil
  }

  private static func parseCaptions(_ text: String) -> [Passage] {
    paragraphs(in: text).compactMap { paragraph in
      let lines = paragraph.split(separator: "\n", omittingEmptySubsequences: false)
      guard let first = lines.first else { return nil }
      // WebVTT headers, notes and styles never represent dialogue.
      let opening = first.split(whereSeparator: \.isWhitespace).first
      guard opening != "WEBVTT", opening != "NOTE", opening != "STYLE", opening != "REGION"
      else { return nil }
      // A first line can be an SRT number or a WebVTT cue identifier.
      let timingIndex = first.contains("-->") ? 0 : 1
      guard lines.indices.contains(timingIndex) else { return nil }
      let timing = lines[timingIndex].components(separatedBy: "-->")
      guard timing.count == 2,
        let start = timestamp(timing[0]),
        let endToken = timing[1].split(whereSeparator: \.isWhitespace).first,
        let end = timestamp(String(endToken)), end >= start
      else { return nil }

      let rawText = lines.dropFirst(timingIndex + 1).joined(separator: " ")
      let voiceTag = capture(in: rawText, using: voice, at: 1)
      let speaker = voiceTag.map(sanitizedText)
      return Passage(text: sanitizedText(rawText), speaker: speaker, start: start, end: end)
    }
  }

  private struct JSONTranscript: Decodable {
    struct Segment: Decodable {
      let start: Double?
      let end: Double?
      let speaker: String?
      let body: String?

      enum CodingKeys: String, CodingKey {
        case start = "startTime"
        case end = "endTime"
        case speaker, body
      }

      init(from decoder: any Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        start = try? container?.decode(Double.self, forKey: .start)
        end = try? container?.decode(Double.self, forKey: .end)
        speaker = try? container?.decode(String.self, forKey: .speaker)
        body = try? container?.decode(String.self, forKey: .body)
      }
    }

    let segments: [Segment]
  }

  private static func parseJSON(_ text: String) throws -> [Passage] {
    guard let transcript = try? JSONDecoder().decode(JSONTranscript.self, from: Data(text.utf8))
    else { throw TranscriptError.unsupported }
    return transcript.segments.compactMap { segment in
      guard let body = segment.body else { return nil }
      return Passage(text: body, speaker: segment.speaker, start: segment.start, end: segment.end)
    }
  }

  private static func parseHTML(_ html: String) -> [Passage] {
    // Extract plain text only. No HTML, external resources or styles are rendered.
    let source = replacing(in: html, using: invisibleHTML, with: "")
    let content = capture(in: source, using: article, at: 1) ?? source
    var speaker: String?
    var time: TimeInterval?
    let fragments = htmlPassages.matches(in: content, range: fullRange(of: content))
    let passages = fragments.compactMap { item -> Passage? in
      guard let kind = substring(in: content, match: item, at: 1)?.lowercased(),
        let body = substring(in: content, match: item, at: 2)
      else { return nil }
      let text = sanitizedText(body)
      switch kind {
      case "cite":
        speaker = text.trimmingCharacters(in: CharacterSet(charactersIn: ": "))
      case "time":
        time = timestamp(text)
      case "p":
        let passage = Passage(text: text, speaker: speaker, start: time)
        time = nil
        return passage
      default:
        break
      }
      return nil
    }

    guard passages.isEmpty else { return passages }
    let lineBreaks = replacing(in: content, using: htmlBreaks, with: "\n\n")
    return paragraphs(in: lineBreaks).map { Passage(text: sanitizedText($0)) }
  }

  private static func timestamp(_ token: String) -> TimeInterval? {
    let fields = token.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: ",", with: ".")
      .split(separator: ":", omittingEmptySubsequences: false)
    guard !fields.isEmpty, fields.count <= 3 else { return nil }

    let numbers = fields.compactMap { Double($0) }
    guard numbers.count == fields.count,
      numbers.allSatisfy({ $0.isFinite && $0 >= 0 }),
      numbers.dropLast().allSatisfy({ $0.rounded(.towardZero) == $0 }),
      numbers.dropFirst().allSatisfy({ $0 < 60 })
    else { return nil }
    return numbers.reduce(0) { $0 * 60 + $1 }
  }

  private static func paragraphs(in text: String) -> [String] {
    let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    var result: [String] = []
    var lines: [Substring] = []
    for line in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
      if line.allSatisfy(\.isWhitespace) {
        if !lines.isEmpty {
          result.append(lines.joined(separator: "\n"))
          lines.removeAll(keepingCapacity: true)
        }
      } else {
        lines.append(line)
      }
    }
    if !lines.isEmpty { result.append(lines.joined(separator: "\n")) }
    return result
  }

  private static func sanitizedText(_ text: String) -> String {
    let plain = replacing(in: text, using: tags, with: "")
    var decoded = plain
    for match in entities.matches(in: plain, range: fullRange(of: plain)).reversed() {
      guard let value = substring(in: plain, match: match, at: 1),
        let replacement = entityValue(value),
        let range = Range(match.range, in: decoded)
      else { continue }
      decoded.replaceSubrange(range, with: replacement)
    }
    return decoded.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  private static func entityValue(_ name: String) -> String? {
    if let value = namedEntities[name] { return value }
    let codePoint: UInt32?
    if name.hasPrefix("#x") || name.hasPrefix("#X") {
      codePoint = UInt32(name.dropFirst(2), radix: 16)
    } else if name.hasPrefix("#") {
      codePoint = UInt32(name.dropFirst(), radix: 10)
    } else {
      return nil
    }
    guard let codePoint, let scalar = Unicode.Scalar(codePoint), codePoint >= 32 else { return nil }
    return String(scalar)
  }

  private static func fullRange(of text: String) -> NSRange {
    NSRange(text.startIndex..<text.endIndex, in: text)
  }

  private static func replacing(
    in text: String, using expression: NSRegularExpression, with replacement: String
  ) -> String {
    expression.stringByReplacingMatches(
      in: text, range: fullRange(of: text), withTemplate: replacement)
  }

  private static func capture(
    in text: String, using expression: NSRegularExpression, at index: Int
  ) -> String? {
    guard let match = expression.firstMatch(in: text, range: fullRange(of: text)) else {
      return nil
    }
    return substring(in: text, match: match, at: index)
  }

  private static func substring(in text: String, match: NSTextCheckingResult, at index: Int)
    -> String?
  {
    Range(match.range(at: index), in: text).map { String(text[$0]) }
  }

  private static let voice = try! NSRegularExpression(pattern: #"(?i)<v(?:\.[^\s>]+)*\s+([^>]+)>"#)
  private static let tags = try! NSRegularExpression(pattern: #"<[^<>]*>"#)
  private static let entities = try! NSRegularExpression(pattern: #"&([#a-zA-Z0-9]{1,32});"#)
  private static let invisibleHTML = try! NSRegularExpression(
    pattern:
      #"(?is)<!--.*?-->|<(head|script|style|template|noscript|nav|footer)\b[^>]*>.*?</\1\s*>"#
  )
  private static let article = try! NSRegularExpression(
    pattern: #"(?is)<article\b[^>]*>(.*?)</article\s*>"#)
  private static let htmlPassages = try! NSRegularExpression(
    pattern: #"(?is)<(cite|time|p)\b[^>]*>(.*?)</\1\s*>"#
  )
  private static let htmlBreaks = try! NSRegularExpression(
    pattern: #"(?i)<br\s*/?>|</(div|li|h[1-6])\s*>"#)
  private static let namedEntities = [
    "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
    "ldquo": "“", "rdquo": "”", "lsquo": "‘", "rsquo": "’", "ndash": "–", "mdash": "—",
    "lrm": "\u{200E}", "rlm": "\u{200F}", "hellip": "…", "bull": "•",
  ]
}
