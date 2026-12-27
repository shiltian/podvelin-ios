import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Loads artwork through a cache that keeps it as its HTTP headers allow, no larger than it's
/// shown, and keeps the images made from it at each size they're shown in memory, with the
/// color screens take from it.
actor ArtworkStore {
  struct Request: Hashable, Sendable {
    let url: URL
    let maximumPixels: Int

    var cacheKey: NSString { "\(maximumPixels)|\(url.absoluteString)" as NSString }
  }

  /// Artwork made at a size it's shown at, and its color.
  struct Artwork: Sendable {
    /// The color of artwork with too little color of its own: a dark green.
    static let fallbackTint = Color(red: 0.16, green: 0.24, blue: 0.23)

    let image: CGImage
    /// The artwork's strongest colors, darkened enough for white text.
    let tint: Color

    static func tint(of image: CGImage) -> Color {
      let side = 16
      guard let space = CGColorSpace(name: CGColorSpace.sRGB),
        let sample = CGContext(
          data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
          space: space,
          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue
        ),
        let bytes = sample.data?.assumingMemoryBound(to: UInt8.self)
      else { return fallbackTint }

      sample.interpolationQuality = .medium
      sample.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))

      var red = 0.0
      var green = 0.0
      var blue = 0.0
      var totalWeight = 0.0
      for index in stride(from: 0, to: side * side * 4, by: 4) {
        let opacity = Double(bytes[index + 3])
        guard opacity >= 192 else { continue }

        let r = Double(bytes[index]) / opacity
        let g = Double(bytes[index + 1]) / opacity
        let b = Double(bytes[index + 2]) / opacity
        let chroma = max(r, g, b) - min(r, g, b)
        let weight = chroma * chroma
        red += weight * r
        green += weight * g
        blue += weight * b
        totalWeight += weight
      }

      guard totalWeight > 0.2 else { return fallbackTint }
      // Keep the artwork's hue, darkened enough for white text.
      return Color(
        red: 0.04 + 0.5 * red / totalWeight,
        green: 0.04 + 0.5 * green / totalWeight,
        blue: 0.04 + 0.5 * blue / totalWeight
      )
    }
  }

  static let shared = ArtworkStore()

  private static let cacheCapacity = 256 * 1_024 * 1_024
  /// The largest response the cache keeps, which `URLCache` sets at a twentieth of its size.
  private static let maximumCachedBytes = cacheCapacity / 20
  private static let maximumSourceBytes = 64 * 1_024 * 1_024
  /// Artwork larger than it's shown is kept at this size, so it's quick to show again.
  private static let maximumStoredPixels = Request.largestPixelSize
  /// Room for the artwork of the screens a session moves between. Artwork made at the
  /// largest size takes 4 MB.
  private static let memoryCapacity = 96 * 1_024 * 1_024

  private let cache: URLCache
  private let http: PodcastHTTPClient
  /// `NSCache` is thread-safe, so what it keeps is read without waiting for the store.
  nonisolated(unsafe) private let made = NSCache<NSString, ArtworkBox>()
  /// The color of each artwork, which is the same at every size it's made at.
  nonisolated(unsafe) private let tints = NSCache<NSURL, TintBox>()
  /// Artwork being made at a size, and the artwork it's made from, shared by the views that
  /// wait for it. Either stops once no view waits for it, as when rows scroll away.
  private let loads = SharedLoads<Request, Artwork?>()
  private let sources = SharedLoads<URL, Data?>()
  /// Artwork that can't be shown, as when it's gone or isn't an image, so it isn't downloaded
  /// again each time it's shown. Artwork that couldn't be reached is tried again.
  private var unavailable: Set<URL> = []

  /// What loading artwork found.
  private enum Source: Sendable {
    case image(Data)
    /// The server couldn't be reached or couldn't answer for now.
    case unreachable
    /// The server answered with an error, or with something that isn't an image.
    case unavailable

    var image: Data? {
      guard case .image(let data) = self else { return nil }
      return data
    }
  }

  private final class ArtworkBox: Sendable {
    let artwork: Artwork

    init(_ artwork: Artwork) { self.artwork = artwork }
  }

  private final class TintBox: Sendable {
    let tint: Color

    init(_ tint: Color) { self.tint = tint }
  }

  init(
    cache: URLCache = URLCache(
      memoryCapacity: 8 * 1_024 * 1_024, diskCapacity: cacheCapacity,
      directory: .cachesDirectory.appending(path: "Podvelin/Artwork", directoryHint: .isDirectory)),
    configuration: URLSessionConfiguration = .ephemeral
  ) {
    configuration.httpMaximumConnectionsPerHost = 4
    self.cache = cache
    http = PodcastHTTPClient(configuration: configuration, cache: cache)
    made.totalCostLimit = Self.memoryCapacity
    tints.countLimit = 1_000
  }

  /// The artwork made for a request, if it's still kept in memory. It's read without waiting,
  /// so a list can show artwork it has shown before as it shows its rows.
  nonisolated func cachedArtwork(for request: Request) -> Artwork? {
    made.object(forKey: request.cacheKey)?.artwork
  }

  /// The color of the artwork at a URL, if it's been made at any size and is still kept. It's
  /// read without waiting, so a screen takes on its artwork's color as it shows the artwork.
  nonisolated func cachedTint(for url: URL?) -> Color? {
    url.flatMap { tints.object(forKey: $0 as NSURL)?.tint }
  }

  func artwork(for request: Request) async -> Artwork? {
    if let hit = cachedArtwork(for: request) { return hit }
    return try? await loads.value(for: request, priority: .utility) { [self] in
      await make(request)
    }
  }

  /// Makes artwork for a request and keeps it in memory, with its color.
  private func make(_ request: Request) async -> Artwork? {
    let tint = cachedTint(for: request.url)
    guard let data = await source(for: request.url), !Task.isCancelled,
      let artwork = await Self.artwork(
        from: data, maximumPixels: request.maximumPixels, tint: tint)
    else { return nil }
    let image = artwork.image
    made.setObject(
      ArtworkBox(artwork), forKey: request.cacheKey, cost: image.bytesPerRow * image.height)
    tints.setObject(TintBox(artwork.tint), forKey: request.url as NSURL)
    return artwork
  }

  /// The artwork as the cache keeps it.
  private func source(for url: URL) async -> Data? {
    guard !unavailable.contains(url) else { return nil }
    return try? await sources.value(for: url, priority: .utility) { [self] in
      let source = await Self.download(url, http: http, cache: cache)
      if case .unavailable = source { await markUnavailable(url) }
      return source.image
    }
  }

  private func markUnavailable(_ url: URL) { unavailable.insert(url) }

  /// Artwork from the cache or its server. Artwork larger than it's shown, or too large for the
  /// cache, is kept scaled down instead, so it's quick to show again and isn't downloaded each
  /// time it's shown.
  @concurrent
  private static func download(_ url: URL, http: PodcastHTTPClient, cache: URLCache) async
    -> Source
  {
    let request = URLRequest(url: url)
    let response: PodcastHTTPClient.Response
    do {
      response = try await http.fetch(request, limit: maximumSourceBytes)
    } catch let error as PodcastServiceError where !error.isUnreachable {
      return .unavailable
    } catch {
      return .unreachable
    }
    guard let source = imageSource(from: response.data) else { return .unavailable }
    guard isOversized(source, bytes: response.data.count) else { return .image(response.data) }
    guard let scaled = await scaledDown(response.data) else { return .unavailable }
    cache.storeCachedResponse(
      CachedURLResponse(response: response.http, data: scaled), for: request)
    return .image(scaled)
  }

  private static func imageSource(from data: Data) -> CGImageSource? {
    guard
      let source = CGImageSourceCreateWithData(
        data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    else { return nil }
    return source
  }

  /// Whether artwork is larger than it's shown, or too large for the cache.
  private static func isOversized(_ source: CGImageSource, bytes: Int) -> Bool {
    guard bytes <= maximumCachedBytes else { return true }
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
    let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
    return max(width, height) > maximumStoredPixels
  }

  /// Makes artwork at a size, and its color unless that's known from another size.
  @concurrent
  private static func artwork(from data: Data, maximumPixels: Int, tint: Color?) async
    -> Artwork?
  {
    guard let image = await thumbnail(from: data, maximumPixels: maximumPixels) else {
      return nil
    }
    return Artwork(image: image, tint: tint ?? Artwork.tint(of: image))
  }

  @concurrent
  private static func scaledDown(_ data: Data) async -> Data? {
    guard let image = await thumbnail(from: data, maximumPixels: maximumStoredPixels) else {
      return nil
    }
    let scaled = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        scaled, UTType.jpeg.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(
      destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    return CGImageDestinationFinalize(destination) ? scaled as Data : nil
  }

  @concurrent
  private static func thumbnail(from data: Data, maximumPixels: Int) async -> CGImage? {
    guard let source = imageSource(from: data) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: maximumPixels,
      kCGImageSourceShouldCacheImmediately: true,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
  }
}

extension ArtworkStore.Request {
  /// The largest size artwork is shown at, as in the player and on the Lock Screen.
  static let largestPixelSize = 1_024
  /// The sizes artwork is made at, so artwork shown at similar sizes, such as in an iPhone row
  /// and a CarPlay row, is made once, while none is made at much more than it's shown.
  private static let pixelSizes = [128, 256, 384, 512, 768, largestPixelSize]

  /// Artwork shown `side` points wide on a screen of `scale`.
  init(url: URL, side: CGFloat, scale: CGFloat) {
    let pixels = side * scale
    self.init(
      url: url,
      maximumPixels: Self.pixelSizes.first { CGFloat($0) >= pixels } ?? Self.largestPixelSize)
  }
}
