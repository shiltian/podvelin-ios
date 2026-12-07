import Foundation
import Testing

@testable import Podvelin

struct DeviceTranscriptTests {
  private let edition = TranscriptMediaEdition(
    audioURL: URL(string: "https://cdn.example.com/e1.mp3")!, duration: 3_600)

  private func transcript(made parts: [Range<TimeInterval>] = []) -> DeviceTranscript {
    DeviceTranscript(edition: edition, language: "en_US", duration: 3_600, made: RangeSet(parts))
  }

  private func passage(_ text: String, _ start: TimeInterval, _ end: TimeInterval)
    -> TranscriptDocument.Passage
  {
    TranscriptDocument.Passage(text: text, start: start, end: end)
  }

  /// While an episode streams, only what plays soon is made, and more once little is left.
  @Test func staysAheadOfThePlayer() {
    #expect(transcript().nextPart(from: 0, all: false) == 0..<600)
    let started = transcript(made: [0..<600])
    #expect(started.nextPart(from: 299, all: false) == nil)
    #expect(started.nextPart(from: 301, all: false) == 600..<901)
    // A skip ahead starts a little before the new position.
    #expect(started.nextPart(from: 2_000, all: false) == 1_995..<2_600)
    // What was made before isn't made again.
    #expect(transcript(made: [400..<700]).nextPart(from: 100, all: false) == 95..<400)
    #expect(started.nextPart(from: 3_590, all: false) == 3_585..<3_600)
    #expect(transcript(made: [3_500..<3_600]).nextPart(from: 3_600, all: false) == nil)
  }

  /// A whole episode is made from the playing position to its end, then from its start.
  @Test func makesWholeEpisodes() {
    var transcript = transcript()
    var starts: [TimeInterval] = []
    while let part = transcript.nextPart(from: 2_005, all: true) {
      starts.append(part.lowerBound)
      transcript.finish(part, at: part.upperBound)
    }
    #expect(starts == [2_000, 2_600, 3_200, 0, 600, 1_200, 1_800])
    #expect(transcript.isComplete)
  }

  /// A part that ends in the middle of a sentence leaves it to the next part, unless the audio
  /// ends there or what follows is made already.
  @Test func leavesCutOffPassagesToTheNextPart() {
    let cut = passage("catch up with a", 596, 600.01)
    #expect(transcript().cutsOff(cut, atEndOf: 0..<600))
    #expect(!transcript().cutsOff(passage("Whole.", 590, 596), atEndOf: 0..<600))
    #expect(!transcript(made: [600..<900]).cutsOff(cut, atEndOf: 0..<600))
    #expect(!transcript().cutsOff(passage("Bye.", 3_596, 3_600), atEndOf: 3_000..<3_600))
    // A part that's all one passage is kept, so the next one gets further.
    #expect(!transcript().cutsOff(passage("Long.", 0, 600), atEndOf: 0..<600))
  }

  /// Passages found before ones already shown go in their place, and the others keep their
  /// identities, so the reader stays where it is.
  @Test func passagesStayInOrder() throws {
    var transcript = transcript()
    transcript.add(passage("Third.", 1_000, 1_005), foundIn: 995..<1_600)
    let shown = try #require(transcript.document?.cues.first?.id)
    transcript.add(passage("First.", 0, 5), foundIn: 0..<600)
    transcript.add(passage("Second.", 5, 9), foundIn: 0..<600)
    transcript.add(passage("Second again.", 5, 9), foundIn: 0..<600)
    let cues = try #require(transcript.document?.cues)
    #expect(cues.map(\.text) == ["First.", "Second.", "Third."])
    #expect(cues.last?.id == shown)
    #expect(Array(transcript.made.ranges) == [0..<9, 995..<1_005])
  }
}
