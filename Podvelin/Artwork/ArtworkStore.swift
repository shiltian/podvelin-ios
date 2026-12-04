import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Loads artwork through a cache that keeps it as its HTTP headers allow, and keeps the
/// images made from it at each size they're shown in memory.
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
  /// Artwork too large to cache is kept at this size, beyond any it's shown at.
  private static let maximumStoredPixels = 2_048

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
    images.totalCostLimit = 32 * 1_024 * 1_024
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

  /// The artwork as the cache keeps it. Artwork too large for the cache is kept scaled down
  /// instead, so it isn't downloaded each time it's shown.
  private func source(for url: URL) async -> Data? {
    if let running = sources[url] { return await running.value }
    let task = Task<Data?, Never>(priority: .utility) { [http, cache] in
      let request = URLRequest(url: url)
      guard let response = try? await http.fetch(request, limit: Self.maximumSourceBytes),
        Self.imageSource(from: response.data) != nil
      else { return nil }
      guard response.data.count > Self.maximumCachedBytes else { return response.data }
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
  /// The sizes artwork is made at, so artwork shown at similar sizes, such as in an iPhone row
  /// and a CarPlay row, is made once.
  private static let pixelSizes = [128, 256, 512, 1_024]

  /// Artwork shown `side` points wide on a screen of `scale`.
  init(url: URL, side: CGFloat, scale: CGFloat) {
    let pixels = side * scale
    self.init(url: url, maximumPixels: Self.pixelSizes.first { CGFloat($0) >= pixels } ?? 1_024)
  }
}
