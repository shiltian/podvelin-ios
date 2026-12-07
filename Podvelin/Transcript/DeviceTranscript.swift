import Foundation

/// A transcript made on this iPhone part by part, as far as it's made. Times are in seconds.
struct DeviceTranscript: Sendable {
  typealias Part = Range<TimeInterval>

  /// How far ahead of the playing position it's made, and how little left ahead has more made.
  static let lookahead: TimeInterval = 10 * 60
  static let leastAhead: TimeInterval = 5 * 60
  /// How much is made before it's saved, and before a new playing position is turned to.
  static let longestPart: TimeInterval = 10 * 60
  /// How far before the playing position it starts, to get the start of what's being said.
  static let leadIn: TimeInterval = 5

  let edition: TranscriptMediaEdition
  let language: String
  /// How long its media is. Copies of an episode with other ads have other lengths.
  let duration: TimeInterval
  private(set) var made: RangeSet<TimeInterval>
  private(set) var passages: [TranscriptDocument.Passage]

  init(
    edition: TranscriptMediaEdition, language: String, duration: TimeInterval,
    made: RangeSet<TimeInterval> = RangeSet(), passages: [TranscriptDocument.Passage] = []
  ) {
    self.edition = edition
    self.language = language
    self.duration = duration
    self.made = made
    self.passages = passages
  }

  var isComplete: Bool { made == RangeSet(0..<duration) }

  /// What's made of it, to read. Nil until something said is found.
  var document: TranscriptDocument? {
    try? TranscriptDocument(origin: .onDevice, language: language, passages: passages)
  }

  // MARK: What to make next

  /// The next part to make, which is what plays next. With `all`, that's followed by the rest
  /// of the episode, and then by what's before the playing position.
  func nextPart(from position: TimeInterval, all: Bool) -> Part? {
    let ahead = gap(from: max(0, min(position, duration) - Self.leadIn))
    if all {
      return (ahead ?? gap(from: 0)).map { gap in
        gap.lowerBound..<min(gap.upperBound, gap.lowerBound + Self.longestPart)
      }
    }
    guard let ahead, ahead.lowerBound < position + Self.leastAhead else { return nil }
    return ahead.lowerBound..<min(ahead.upperBound, position + Self.lookahead)
  }

  /// The first part from a time on that isn't made.
  private func gap(from time: TimeInterval) -> Part? {
    let start = made.ranges.first { $0.contains(time) }?.upperBound ?? time
    let end = made.ranges.first { $0.lowerBound > start }?.lowerBound ?? duration
    return start < end ? start..<end : nil
  }

  // MARK: Making it

  /// Adds a passage found in a part, whose audio is made up to the passage's end.
  mutating func add(_ passage: TranscriptDocument.Passage, foundIn part: Part) {
    guard let start = passage.start, let end = passage.end else { return }
    let index = passages.lastIndex { ($0.start ?? 0) <= start }.map { $0 + 1 } ?? 0
    if index == 0 || passages[index - 1].start != start { passages.insert(passage, at: index) }
    finish(part, at: end)
  }

  /// Counts a part as made up to a time.
  mutating func finish(_ part: Part, at end: TimeInterval) {
    let end = min(end, duration)
    if end > part.lowerBound { made.insert(contentsOf: part.lowerBound..<end) }
  }

  /// Whether a part ends in the middle of a passage, which the next part then starts with.
  func cutsOff(_ passage: TranscriptDocument.Passage, atEndOf part: Part) -> Bool {
    guard let start = passage.start, let end = passage.end, start > part.lowerBound,
      end > part.upperBound - 1
    else { return false }
    return gap(from: part.upperBound)?.lowerBound == part.upperBound
  }
}
