import Foundation
import ImageIO
import Network
import UniformTypeIdentifiers

actor ArtworkStore {
  struct Request: Hashable, Sendable {
    let url: URL
    let maximumPixels: Int

    var cacheKey: NSString { "\(maximumPixels)|\(url.absoluteString)" as NSString }
  }

  static let shared = ArtworkStore()

  private static let maximumSourceBytes = 12 * 1_024 * 1_024
  /// Artwork too large to keep as published is kept at this size, beyond any it's shown at.
  private static let maximumStoredPixels = 2_048
  private static let defaultFreshness: TimeInterval = 14 * 86_400

  private let session: URLSession
  private let directory: URL
  private let cache = NSCache<NSString, ImageBox>()
  private lazy var responses = URLCache(
    memoryCapacity: 8 * 1_024 * 1_024, diskCapacity: 128 * 1_024 * 1_024, directory: directory
  )
  private var inflight: [Request: Task<ImageBox?, Never>] = [:]
  private var sourceTasks: [URL: Task<Source?, Never>] = [:]
  private let staleRetries = NSCache<NSURL, RetryWindow>()
  private var pathMonitor: NWPathMonitor?
  private var networkStatus: NWPath.Status?
  private var networkRevision: UInt64 = 0

  private final class RetryWindow: Sendable {
    let until = ContinuousClock.now.advanced(by: .seconds(30))
    let revision: UInt64

    init(revision: UInt64) { self.revision = revision }
  }

  private enum Validity: Sendable {
    case fresh(until: Date)
    case stale(RetryWindow?)
    case uncached

    func canReuse(revision: UInt64) -> Bool {
      switch self {
      case .fresh(let expires): expires > .now
      case .stale(let retry?): retry.revision == revision && retry.until > .now
      case .stale(nil), .uncached: false
      }
    }
  }

  private struct Source: Sendable {
    let data: Data
    let validity: Validity
  }

  private final class ImageBox: Sendable {
    let image: CGImage
    let validity: Validity

    init(_ image: CGImage, validity: Validity) {
      self.image = image
      self.validity = validity
    }
  }

  init(
    directory: URL = URL.cachesDirectory.appending(
      path: "Podvelin/Artwork", directoryHint: .isDirectory),
    session: URLSession? = nil
  ) {
    let config = URLSessionConfiguration.ephemeral
    config.httpMaximumConnectionsPerHost = 4
    config.timeoutIntervalForRequest = 15
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.urlCache = nil
    self.session = session ?? URLSession(configuration: config)
    self.directory = directory
    cache.totalCostLimit = 32 * 1_024 * 1_024
    staleRetries.countLimit = 256
  }

  func image(for request: Request) async -> CGImage? {
    if let hit = cache.object(forKey: request.cacheKey) {
      if hit.validity.canReuse(revision: networkRevision) { return hit.image }
      cache.removeObject(forKey: request.cacheKey)
    }
    if let running = inflight[request] { return await running.value?.image }

    let task = Task<ImageBox?, Never>(priority: .utility) {
      guard let source = await sourceData(for: request.url),
        let image = await Self.thumbnail(from: source.data, maximumPixels: request.maximumPixels)
      else { return nil }
      return ImageBox(image, validity: source.validity)
    }
    inflight[request] = task
    let result = await task.value
    inflight[request] = nil
    if let result, result.validity.canReuse(revision: networkRevision) {
      cache.setObject(
        result, forKey: request.cacheKey, cost: result.image.bytesPerRow * result.image.height)
    }
    return result?.image
  }

  private func sourceData(for url: URL) async -> Source? {
    if let running = sourceTasks[url] { return await running.value }
    monitorConnectivity()
    let task = Task<Source?, Never>(priority: .utility) { [session, responses] in
      let revision = networkRevision
      let key = url as NSURL
      let previous = staleRetries.object(forKey: key).flatMap {
        $0.revision == revision && $0.until > .now ? $0 : nil
      }
      let source = await Self.fetchSource(
        for: url, session: session, cache: responses, reuseStale: previous != nil)
      if let source, case .stale = source.validity {
        guard revision == networkRevision else { return source }
        let retry = previous ?? RetryWindow(revision: revision)
        staleRetries.setObject(retry, forKey: key)
        return Source(data: source.data, validity: .stale(retry))
      }
      staleRetries.removeObject(forKey: key)
      return source
    }
    sourceTasks[url] = task
    let data = await task.value
    sourceTasks[url] = nil
    return data
  }

  private func monitorConnectivity() {
    guard pathMonitor == nil else { return }
    let monitor = NWPathMonitor()
    monitor.pathUpdateHandler = { [weak self] path in
      let status = path.status
      Task { await self?.networkChanged(to: status) }
    }
    monitor.start(queue: DispatchQueue(label: "Podvelin.ArtworkConnectivity", qos: .utility))
    pathMonitor = monitor
  }

  private func networkChanged(to status: NWPath.Status) {
    if status == .satisfied, let previous = networkStatus, previous != .satisfied {
      networkRevision &+= 1
      staleRetries.removeAllObjects()
    }
    networkStatus = status
  }

  @concurrent
  private static func fetchSource(
    for url: URL, session: URLSession, cache: URLCache, reuseStale: Bool
  )
    async
    -> Source?
  {
    guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil
    else { return nil }
    let key = URLRequest(url: url)
    var cached = cache.cachedResponse(for: key)
    if let entry = cached, imageSource(from: entry.data) == nil {
      cache.removeCachedResponse(for: key)
      cached = nil
    }
    let previous = cached?.response as? HTTPURLResponse
    let headers = previous.map(HTTPResourcePolicy.headers(from:)) ?? [:]
    let policy = HTTPResourcePolicy(
      headers: headers, storedAt: .now, defaultFreshness: defaultFreshness)
    if let cached, policy.allowsStorage, let expires = cached.userInfo?["expires"] as? Date,
      expires > .now
    {
      return Source(data: cached.data, validity: .fresh(until: expires))
    }
    let stale =
      policy.allowsStale ? cached.map { Source(data: $0.data, validity: .stale(nil)) } : nil
    if reuseStale, let stale { return stale }

    var request = key
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue(headers["etag"], forHTTPHeaderField: "If-None-Match")
    request.setValue(headers["last-modified"], forHTTPHeaderField: "If-Modified-Since")

    do {
      let (file, response) = try await session.download(for: request)
      defer { try? FileManager.default.removeItem(at: file) }
      guard let http = response as? HTTPURLResponse, http.url?.scheme?.lowercased() == "https"
      else { return nil }
      if http.statusCode == 304, let cached, let previous {
        let renewed = HTTPResourcePolicy.revalidatedHeaders(headers, by: http)
        guard
          let response = HTTPURLResponse(
            url: previous.url ?? url, statusCode: 200, httpVersion: nil, headerFields: renewed)
        else { return nil }
        return store(cached.data, response: response, key: key, in: cache)
      }
      if [500, 502, 503, 504].contains(http.statusCode) { return stale }
      guard (200..<300).contains(http.statusCode), http.statusCode != 206,
        let data = try storableImage(at: file)
      else { return nil }
      return store(data, response: http, key: key, in: cache)
    } catch {
      return HTTPResourcePolicy.canReuseAfter(error) ? stale : nil
    }
  }

  private static func store(
    _ data: Data, response: HTTPURLResponse, key: URLRequest, in cache: URLCache
  ) -> Source {
    let policy = HTTPResourcePolicy(
      headers: HTTPResourcePolicy.headers(from: response), storedAt: .now,
      defaultFreshness: defaultFreshness)
    guard policy.allowsStorage else {
      cache.removeCachedResponse(for: key)
      return Source(data: data, validity: .uncached)
    }
    cache.storeCachedResponse(
      CachedURLResponse(
        response: response, data: data, userInfo: ["expires": policy.expires],
        storagePolicy: .allowed
      ),
      for: key
    )
    return Source(data: data, validity: .fresh(until: policy.expires))
  }

  /// A downloaded image as it's kept: as published, or scaled down once when the file is too
  /// large to keep.
  private static func storableImage(at file: URL) throws -> Data? {
    guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0
    else { return nil }
    if size <= maximumSourceBytes {
      let data = try Data(contentsOf: file)
      return imageSource(from: data) == nil ? nil : data
    }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: maximumStoredPixels,
    ]
    let scaled = NSMutableData()
    guard
      let source = CGImageSourceCreateWithURL(
        file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
      let destination = CGImageDestinationCreateWithData(
        scaled, UTType.jpeg.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(
      destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    return CGImageDestinationFinalize(destination) ? scaled as Data : nil
  }

  private static func imageSource(from data: Data) -> CGImageSource? {
    guard (1...maximumSourceBytes).contains(data.count),
      let source = CGImageSourceCreateWithData(
        data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    else { return nil }
    return source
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
