import Foundation

/// What's kept of one episode's stream: its media, with gaps where none has loaded, and a
/// record of the parts that have. `StreamCache` owns and calls it.
final class StreamFile {
  /// The media a server's response is part of, and which parts of it are kept.
  struct Record: Codable, Equatable {
    /// Where the publisher's redirects led. Asking there again skips them, and gets the same
    /// copy from a publisher who makes each listener one with its own ads.
    var location: URL
    let fileExtension: String
    let length: Int
    let entityTag: String?
    let modified: String?
    fileprivate(set) var parts: [Range<Int>] = []

    /// Nil when the response isn't part of a file whose parts can be asked for.
    init?(_ response: HTTPURLResponse, from source: URL, listedType: String?) {
      guard response.statusCode == 206, let location = response.url,
        PodcastURL.isPublicHTTPS(location), !response.isText,
        let total = response.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last,
        let length = Int(total), length > 0
      else { return nil }
      self.location = location
      self.length = length
      fileExtension = response.mediaFileExtension(listedType: listedType, source: source)
      entityTag = response.value(forHTTPHeaderField: "ETag")
      modified = Self.modified(response)
    }

    /// When the media last changed. Some servers say it's whenever they're asked, so as in HTTP's
    /// own rules, a time within a minute of the response's doesn't tell media apart.
    private static func modified(_ response: HTTPURLResponse) -> String? {
      guard let modified = response.value(forHTTPHeaderField: "Last-Modified") else { return nil }
      guard let sent = response.value(forHTTPHeaderField: "Date"),
        let sentDate = try? Date(sent, strategy: .http),
        let modifiedDate = try? Date(modified, strategy: .http)
      else { return modified }
      return sentDate.timeIntervalSince(modifiedDate) < 60 ? nil : modified
    }

    /// What a request for another part can name the media by. A weak tag can't.
    var validator: String? {
      if let entityTag, !entityTag.hasPrefix("W/") { return entityTag }
      return modified
    }

    /// Whether parts of both fit together. Publishers replace media at the same address.
    func isSameMedia(as other: Self) -> Bool {
      guard length == other.length else { return false }
      if let entityTag, let otherTag = other.entityTag { return entityTag == otherTag }
      if let modified, let otherDate = other.modified { return modified == otherDate }
      return true
    }
  }

  /// How much media loads before the record of it is saved, which is the most that loads
  /// again after the app is ended.
  private static let saveInterval = 1_000_000

  let directory: URL
  var record: Record
  private var parts: RangeSet<Int>
  private var handle: FileHandle?
  private var unsaved = 0

  var mediaURL: URL { directory.appending(path: "media.\(record.fileExtension)") }
  var isComplete: Bool { parts == RangeSet(0..<record.length) }

  /// What's kept in a directory, when there's anything.
  init?(in directory: URL) {
    self.directory = directory
    guard let data = try? Data(contentsOf: Self.recordURL(in: directory)),
      let record = try? JSONDecoder().decode(Record.self, from: data)
    else { return nil }
    self.record = record
    parts = RangeSet(record.parts)
    // The system can remove either file when storage is low.
    let size = try? mediaURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
    guard let size, let last = record.parts.last, last.upperBound <= size else { return nil }
  }

  /// A place for media nothing is kept of yet. What was in the directory is removed.
  init(in directory: URL, for record: Record) throws {
    self.directory = directory
    self.record = record
    parts = RangeSet()
    try? FileManager.default.removeItem(at: directory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data().write(to: mediaURL)
  }

  /// The kept part from an offset on, or nil when there's a gap there.
  func part(from offset: Int) -> Range<Int>? {
    parts.ranges.first { $0.contains(offset) }.map { offset..<$0.upperBound }
  }

  /// Where the gap at an offset ends.
  func gapEnd(from offset: Int) -> Int {
    parts.ranges.first { $0.lowerBound > offset }?.lowerBound ?? record.length
  }

  /// From the first gap to the end of the last, or nil when there are none.
  var missing: Range<Int>? {
    let gaps = RangeSet(0..<record.length).subtracting(parts).ranges
    return gaps.first.flatMap { first in gaps.last.map { first.lowerBound..<$0.upperBound } }
  }

  /// Whether a response gave what's missing, in a file of a size.
  func isMissingPart(_ response: HTTPURLResponse, size: Int) -> Bool {
    guard let missing, size == missing.count,
      let received = Record(response, from: record.location, listedType: nil),
      received.isSameMedia(as: record),
      let range = response.value(forHTTPHeaderField: "Content-Range")
    else { return false }
    return range.hasPrefix("bytes \(missing.lowerBound)-")
  }

  /// The media file mapped into memory, for reading the parts kept by now.
  func map() throws -> Data {
    try Data(contentsOf: mediaURL, options: .alwaysMapped)
  }

  func write(_ data: Data, at offset: Int) throws {
    let handle = try handle ?? FileHandle(forUpdating: mediaURL)
    self.handle = handle
    try handle.seek(toOffset: UInt64(offset))
    try handle.write(contentsOf: data)
    parts.insert(contentsOf: offset..<offset + data.count)
    unsaved += data.count
    if unsaved >= Self.saveInterval { save() }
  }

  /// Fills in what's missing from a file of it.
  func fill(from url: URL) throws {
    guard let missing else { return }
    let rest = try Data(contentsOf: url, options: .alwaysMapped)
    guard rest.count == missing.count else { throw CocoaError(.fileReadCorruptFile) }
    for start in stride(from: 0, to: rest.count, by: Self.saveInterval) {
      let piece = rest[start..<min(start + Self.saveInterval, rest.count)]
      try write(piece, at: missing.lowerBound + start)
    }
  }

  /// Saves which parts are kept. Until it's saved, media written counts as a gap.
  func save() {
    guard unsaved > 0 else { return }
    record.parts = Array(parts.ranges)
    guard let data = try? JSONEncoder().encode(record),
      (try? data.write(to: Self.recordURL(in: directory), options: .atomic)) != nil
    else { return }
    unsaved = 0
  }

  func close() {
    save()
    try? handle?.close()
    handle = nil
  }

  private static func recordURL(in directory: URL) -> URL {
    directory.appending(path: "record.json")
  }
}
