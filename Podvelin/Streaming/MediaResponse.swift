import Foundation
import UniformTypeIdentifiers

extension HTTPURLResponse {
  /// Whether the server sent a page, a playlist, or a message rather than a media file.
  var isText: Bool {
    let type = mimeType?.lowercased() ?? ""
    return type.hasPrefix("text/") || type.contains("mpegurl") || type == "application/json"
  }

  /// The extension to name the media file with. The player reads a file by the type its name
  /// gives, so it's the first media type found: the server's, then the one the feed lists.
  /// Podcast audio of no recognizable type is almost always MP3.
  func mediaFileExtension(listedType: String?, source: URL) -> String {
    let candidates = [
      suggestedFilename.map { URL(fileURLWithPath: $0).pathExtension },
      mimeType.flatMap { UTType(mimeType: $0)?.preferredFilenameExtension },
      listedType.flatMap { UTType(mimeType: $0)?.preferredFilenameExtension },
      source.pathExtension,
    ]
    return candidates.compactMap { $0?.lowercased() }.first {
      UTType(filenameExtension: $0)?.conforms(to: .audiovisualContent) == true
    } ?? "mp3"
  }
}
