import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Loads artwork through a cache that keeps it as its HTTP headers allow, no larger than it's
/// shown, and keeps the images made from it at each size they're shown in memory.
actor ArtworkStore {
  struct Request: Hashable, Sendable {
    let url: URL
    let maximumPixels: Int

    var cacheKey: NSString { "\(maximumPixels)|\(url.absoluteString)" as NSString }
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
  /// `NSCache` is thread-safe, so the images it keeps are read without waiting for the store.
  nonisolated(unsafe) private let images = NSCache<NSString, ImageBox>()
  private var inflight: [Request: Task<CGImage?, Never>] = [:]
  private var sources: [URL: Task<Data?, Never>] = [:]

  private final class ImageBox: Sendable {
    let image: CGImage

    init(_ image: CGImage) { self.image = image }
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
    images.totalCostLimit = Self.memoryCapacity
  }

  /// The image made for a request, if it's still kept in memory. It's read without waiting, so
  /// a list can show artwork it has shown before as it shows its rows.
  nonisolated func cachedImage(for request: Request) -> CGImage? {
    images.object(forKey: request.cacheKey)?.image
  }

  func image(for request: Request) async -> CGImage? {
    if let hit = cachedImage(for: request) { return hit }
    if let running = inflight[request] { return await running.value }

    let task = Task<CGImage?, Never>(priority: .utility) {
      guard let data = await source(for: request.url) else { return nil }
      return await Self.thumbnail(from: data, maximumPixels: request.maximumPixels)
    }
    inflight[request] = task
    let image = await task.value
    inflight[request] = nil
    if let image {
      images.setObject(
        ImageBox(image), forKey: request.cacheKey, cost: image.bytesPerRow * image.height)
    }
    return image
  }

  /// The artwork as the cache keeps it. Artwork larger than it's shown, or too large for the
  /// cache, is kept scaled down instead, so it's quick to show again and isn't downloaded each
  /// time it's shown.
  private func source(for url: URL) async -> Data? {
    if let running = sources[url] { return await running.value }
    let task = Task<Data?, Never>(priority: .utility) { [http, cache] in
      let request = URLRequest(url: url)
      guard let response = try? await http.fetch(request, limit: Self.maximumSourceBytes),
        let source = Self.imageSource(from: response.data)
      else { return nil }
      guard Self.isOversized(source, bytes: response.data.count) else { return response.data }
      guard let scaled = await Self.scaledDown(response.data) else { return nil }
      cache.storeCachedResponse(
        CachedURLResponse(response: response.http, data: scaled), for: request)
      return scaled
    }
    sources[url] = task
    let data = await task.value
    sources[url] = nil
    return data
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
  /// The largest size artwork is shown at.
  fileprivate static let largestPixelSize = 1_024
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
