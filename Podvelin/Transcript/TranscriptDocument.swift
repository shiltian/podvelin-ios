import Foundation

struct TranscriptDocument: Codable, Sendable {
  enum Origin: String, Codable, Sendable {
    case publisher
    case onDevice
  }

  struct Passage: Sendable {
    var text: String
    var speaker: String?
    var start: TimeInterval?
    var end: TimeInterval?
  }

  struct Cue: Codable, Identifiable, Sendable {
    let id: Int
    let text: String
    let speaker: String?
    let start: TimeInterval?
    let end: TimeInterval?
  }

  let origin: Origin
  let language: String?
  let cues: [Cue]

  init(origin: Origin, language: String?, passages: [Passage]) throws {
    let passages = passages.compactMap { passage -> Passage? in
      let text = passage.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty else { return nil }
      return Passage(
        text: text,
        speaker: passage.speaker?.trimmingCharacters(in: .whitespacesAndNewlines),
        start: passage.start.flatMap(Self.validTime),
        end: passage.end.flatMap(Self.validTime)
      )
    }
    guard !passages.isEmpty else { throw TranscriptError.empty }

    self.origin = origin
    self.language = language
    let starts = Array(Set(passages.compactMap(\.start))).sorted()
    let nextStarts = Dictionary(uniqueKeysWithValues: zip(starts, starts.dropFirst()))
    cues = passages.enumerated().map { offset, passage in
      let end = passage.start.map { start in
        if let end = passage.end, end > start {
          return end
        }
        if passage.end == start {
          // Extend a zero-length cue briefly without covering the next passage.
          return min(start + 1, nextStarts[start] ?? start + 1)
        }
        return nextStarts[start] ?? start + 5
      }
      // Parts of a transcript made on this iPhone can come before ones already shown, so its cues
      // go by their times.
      let time = origin == .onDevice ? passage.start : nil
      return Cue(
        id: time.map { Int($0 * 1_000) } ?? offset, text: passage.text, speaker: passage.speaker,
        start: passage.start, end: end
      )
    }
  }

  private static func validTime(_ time: TimeInterval) -> TimeInterval? {
    guard time.isFinite, time >= 0, time < 31_536_000 else { return nil }
    return time
  }
}

struct TranscriptTimeline: Sendable {
  private struct Entry: Sendable {
    let cueID: Int
    let start: TimeInterval
    let end: TimeInterval
    let latestEnd: TimeInterval
  }

  private let entries: [Entry]

  init(_ cues: [TranscriptDocument.Cue]) {
    let ranges = cues.compactMap { cue -> (id: Int, start: TimeInterval, end: TimeInterval)? in
      guard let start = cue.start, let end = cue.end, end > start else { return nil }
      return (cue.id, start, end)
    }.sorted { lhs, rhs in
      lhs.start == rhs.start ? lhs.id < rhs.id : lhs.start < rhs.start
    }
    var latestEnd: TimeInterval = 0
    entries = ranges.map { range in
      latestEnd = max(latestEnd, range.end)
      return Entry(
        cueID: range.id, start: range.start, end: range.end, latestEnd: latestEnd
      )
    }
  }

  /// The cue playing at a time, and the one to show there: that one, or else the last before it.
  struct Location: Equatable {
    var active: Int?
    var nearby: Int?
  }

  func cues(at time: TimeInterval?) -> Location {
    guard let time, time.isFinite, !entries.isEmpty else { return Location() }
    var lower = 0
    var upper = entries.count
    while lower < upper {
      let middle = (lower + upper) / 2
      if entries[middle].start <= time {
        lower = middle + 1
      } else {
        upper = middle
      }
    }
    for index in (0..<lower).reversed() {
      let cue = entries[index]
      if cue.latestEnd <= time { break }
      if cue.end > time { return Location(active: cue.cueID, nearby: cue.cueID) }
    }
    return Location(nearby: entries[max(0, lower - 1)].cueID)
  }
}

enum TranscriptError: LocalizedError {
  case unavailable
  case downloadFailed
  case limitExceeded
  case unsupported
  case empty

  var errorDescription: String? {
    switch self {
    case .unavailable:
      "The publisher hasn’t provided a transcript for this episode."
    case .downloadFailed:
      "Podvelin couldn’t load the publisher’s transcript. Check your connection and try again."
    case .limitExceeded:
      "The publisher’s transcript is too large to open."
    case .unsupported:
      "Podvelin couldn’t read the format of the publisher’s transcript."
    case .empty:
      "This transcript doesn’t contain any readable text."
    }
  }
}
