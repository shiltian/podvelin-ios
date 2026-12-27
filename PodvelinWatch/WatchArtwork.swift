import CoreGraphics
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Artwork at the size the watch shows it, kept on the watch so it also shows without a
/// connection.
actor WatchArtwork {
  static let shared = WatchArtwork()
  private static let pixels = 400

  private let directory = URL.cachesDirectory.appending(
    path: "Artwork", directoryHint: .isDirectory)
  private var loads: [URL: Task<CGImage?, Never>] = [:]

  func image(at url: URL) async -> CGImage? {
    let load =
      loads[url]
      ?? Task { [file = directory.appending(path: PodcastURL.digest(url.absoluteString))] in
        if let kept = CGImageSourceCreateWithURL(file as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(kept, 0, nil)
        {
          return image
        }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
              kCGImageSourceCreateThumbnailFromImageAlways: true,
              kCGImageSourceCreateThumbnailWithTransform: true,
              kCGImageSourceThumbnailMaxPixelSize: Self.pixels,
            ] as CFDictionary)
        else { return nil }
        Self.keep(image, at: file)
        return image
      }
    loads[url] = load
    let image = await load.value
    // One that couldn't load is tried again the next time it shows.
    if image == nil { loads[url] = nil }
    return image
  }

  private static func keep(_ image: CGImage, at file: URL) {
    try? FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard
      let destination = CGImageDestinationCreateWithURL(
        file as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
    else { return }
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
  }
}

extension CGImage {
  /// The image's average color, dark enough for white text on it.
  var cardTint: Color? {
    var pixel: [UInt8] = [0, 0, 0, 0]
    let drawn = pixel.withUnsafeMutableBytes { buffer in
      guard
        let context = CGContext(
          data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return false }
      context.interpolationQuality = .medium
      context.draw(self, in: CGRect(x: 0, y: 0, width: 1, height: 1))
      return true
    }
    guard drawn else { return nil }
    let parts = pixel.prefix(3).map { Double($0) / 255 }
    let scale = min(1, 0.32 / max(parts.max() ?? 0, 0.01))
    return Color(red: parts[0] * scale, green: parts[1] * scale, blue: parts[2] * scale)
  }
}

struct ArtworkView: View {
  let image: CGImage?

  var body: some View {
    ZStack {
      if let image {
        Image(decorative: image, scale: 1).resizable().scaledToFill()
      } else {
        Rectangle().fill(.quaternary)
      }
    }
    .frame(width: 34, height: 34)
    .clipShape(.rect(cornerRadius: 6))
    .accessibilityHidden(true)
  }
}
