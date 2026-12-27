import Foundation
import Testing

@testable import Podvelin

struct TranscriptStoreTests {
  private let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
  private let episode = Fixtures.episode("e1", published: .now)

  private var store: TranscriptStore {
    TranscriptStore(directory: root, cache: root.appending(path: "Cache"))
  }

  private var copies: URL { root.appending(path: "Device/" + PodcastURL.digest(episode.id)) }

  private func transcript(made end: TimeInterval) -> DeviceTranscript {
    var transcript = DeviceTranscript(
      edition: TranscriptMediaEdition(episode), language: "en_US", duration: 3_600)
    transcript.add(
      TranscriptDocument.Passage(text: "Hello.", start: 1, end: 2), foundIn: 0..<3_600)
    transcript.finish(0..<3_600, at: end)
    return transcript
  }

  /// Deleting a transcript made on this iPhone removes the copies made for every edition of
  /// the episode's media, so none comes back in its place.
  @Test func deletingADeviceTranscriptRemovesEveryCopy() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = store
    try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
    for name in ["current.json", "earlier.json"] {
      try Data("{}".utf8).write(to: copies.appending(path: name))
    }
    #expect(await store.hasDeviceCopy(for: episode))

    try await store.removeDeviceCopy(for: episode.id)
    #expect(await !store.hasDeviceCopy(for: episode))
  }

  /// A transcript made in part can be read, and goes on from there after the app was ended.
  @Test func partOfATranscriptIsKept() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.save(transcript(made: 600), of: episode.id)

    let copy = try await store.load(for: episode)
    #expect(copy.document.cues.map(\.text) == ["Hello."])
    #expect(copy.canSeek && !copy.isComplete)
    #expect(await store.deviceCopyAvailability(for: episode, lasting: nil) == .partial)
    let edition = TranscriptMediaEdition(episode)
    var saved = try #require(
      await store.deviceTranscript(of: episode.id, in: edition, lasting: 3_600))
    #expect(saved.nextPart(from: 0, all: true) == 600..<1_200)

    saved.finish(600..<3_600, at: 3_600)
    try await store.save(saved, of: episode.id)
    #expect(try await store.load(for: episode).isComplete)
    #expect(await store.deviceCopyAvailability(for: episode, lasting: nil) == .complete)
  }

  /// A publisher can give an episode other ads each time it's loaded. A transcript of another
  /// copy has other times, so it isn't followed or gone on with.
  @Test func anotherCopyOfTheAudioHasOtherTimes() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.save(transcript(made: 3_600), of: episode.id)
    let edition = TranscriptMediaEdition(episode)

    #expect(try await store.load(for: episode, lasting: 3_601).canSeek)
    #expect(try await !store.load(for: episode, lasting: 3_630).canSeek)
    #expect(await store.deviceCopyAvailability(for: episode, lasting: 3_630) == .olderEdition)
    #expect(await store.deviceTranscript(of: episode.id, in: edition, lasting: 3_630) == nil)
  }

  /// Transcripts saved before they were made in parts are whole.
  @Test func earlierTranscriptsAreWhole() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let saved = """
      {"edition":{"audioURL":"\(episode.audioURL)","duration":3600},"document":{"origin":"onDevice",
      "language":"en_US","cues":[{"id":0,"text":"Hello.","start":1,"end":2}]}}
      """
    try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
    try Data(saved.utf8).write(to: copies.appending(path: "earlier.json"))

    let copy = try await store.load(for: episode, lasting: 3_630)
    #expect(copy.canSeek && copy.isComplete)
    #expect(await store.deviceCopyAvailability(for: episode, lasting: nil) == .complete)
  }
}
