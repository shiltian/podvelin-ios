import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import Podvelin

/// Serves artwork by its file type: a large uncompressed TIFF image, and a JPEG image as
/// podcast artwork usually is, wider than it's shown but small enough for the cache.
private final class ArtworkServer: URLProtocol {
  static let tiff = artwork(width: 2_400, height: 2_000, type: .tiff)
  static let jpeg = artwork(width: 3_000, height: 3_000, type: .jpeg)

  private static func artwork(width: Int, height: Int, type: UTType) -> Data {
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let type = UTType(filenameExtension: request.url!.pathExtension)!
    let response = HTTPURLResponse(
      url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
      headerFields: [
        "Content-Type": type.preferredMIMEType!, "Cache-Control": "max-age=3600",
      ])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
    client?.urlProtocol(self, didLoad: type == .tiff ? Self.tiff : Self.jpeg)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

/// Serves artwork that fails by its name: missing, not an image, busy, or unreachable. It counts
/// the requests that reach it for each name.
private final class FailingArtworkServer: URLProtocol {
  static let requests = Mutex<[String: Int]>([:])

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let url = request.url!
    let name = url.deletingPathExtension().lastPathComponent
    // Without a server, the client answers from the cache, which has none of these.
    guard request.cachePolicy != .returnCacheDataDontLoad else {
      client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
      return
    }
    Self.requests.withLock { $0[name, default: 0] += 1 }
    func respond(_ status: Int, _ body: Data) {
      let response = HTTPURLResponse(
        url: url, statusCode: status, httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "image/jpeg"])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: body)
      client?.urlProtocolDidFinishLoading(self)
    }
    switch name {
    case "missing": respond(404, Data())
    case "busy": respond(429, Data())
    case "text": respond(200, Data("not an image".utf8))
    default: client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
    }
  }

  override func stopLoading() {}
}

/// A server that never answers. It counts the loads it starts and those stopped.
private final class SilentArtworkServer: URLProtocol {
  static let started = Mutex(0)
  static let stopped = Mutex(0)

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() { Self.started.withLock { $0 += 1 } }
  override func stopLoading() { Self.stopped.withLock { $0 += 1 } }

  static func wait(until condition: () -> Bool) async throws {
    for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
  }
}

struct ArtworkStoreTests {
  private let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
  private let cache: URLCache
  private let store: ArtworkStore

  init() {
    cache = URLCache(
      memoryCapacity: 1_024 * 1_024, diskCapacity: 256 * 1_024 * 1_024, directory: directory)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ArtworkServer.self]
    store = ArtworkStore(cache: cache, configuration: configuration)
  }

  /// The width of the artwork the cache keeps for a URL.
  private func keptWidth(of url: URL) throws -> Int? {
    let kept = try #require(cache.cachedResponse(for: URLRequest(url: url)))
    let source = try #require(CGImageSourceCreateWithData(kept.data as CFData, nil))
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    return properties?[kCGImagePropertyPixelWidth] as? Int
  }

  /// Artwork too large for the cache is kept scaled down, at the largest size it's shown at,
  /// so it isn't downloaded each time it's shown.
  @Test func oversizedArtworkIsKeptScaledDown() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    #expect(ArtworkServer.tiff.count > 12 * 1_024 * 1_024)
    let url = URL(string: "https://example.com/artwork.tiff")!

    let shown = try #require(await store.artwork(for: .init(url: url, maximumPixels: 300)))
    #expect(max(shown.image.width, shown.image.height) == 300)
    #expect(try keptWidth(of: url) == 1_024)
  }

  /// Artwork wider than it's ever shown is kept at the largest size it's shown at, so showing
  /// it again after the app starts doesn't decode the publisher's full-size image.
  @Test func wideArtworkIsKeptAtTheLargestSizeItsShown() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = URL(string: "https://example.com/artwork.jpeg")!

    let shown = try #require(await store.artwork(for: .init(url: url, maximumPixels: 256)))
    #expect(max(shown.image.width, shown.image.height) == 256)
    #expect(try keptWidth(of: url) == 1_024)
  }

  /// Where artwork is shown, in points on a screen of a scale, and the size it's made at.
  private static let shownSizes: [(side: CGFloat, scale: CGFloat, pixels: Int)] = [
    (44, 3, 256), (76, 3, 256), (90, 3, 384), (132, 3, 512), (220, 3, 768), (520, 3, 1_024),
  ]

  /// Artwork is made at the next size up from where it's shown, so an episode row's artwork
  /// isn't made at more than twice the pixels it shows.
  @Test(arguments: shownSizes)
  func makesArtworkNearTheSizeItsShown(side: CGFloat, scale: CGFloat, pixels: Int) {
    let url = URL(string: "https://example.com/artwork.jpeg")!
    #expect(ArtworkStore.Request(url: url, side: side, scale: scale).maximumPixels == pixels)
  }

  /// Artwork that's gone or isn't an image isn't downloaded again each time it's shown, while
  /// artwork that couldn't be reached is tried again.
  @Test func unavailableArtworkIsntDownloadedAgain() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FailingArtworkServer.self]
    let store = ArtworkStore(cache: cache, configuration: configuration)

    for name in ["missing", "text", "unreachable", "busy"] {
      let url = URL(string: "https://example.com/\(name).jpeg")!
      for _ in 0..<2 {
        #expect(await store.artwork(for: .init(url: url, maximumPixels: 256)) == nil)
      }
    }
    #expect(
      FailingArtworkServer.requests.withLock { $0 } == [
        "missing": 1, "text": 1, "unreachable": 2, "busy": 2,
      ])
  }

  /// Artwork keeps loading while any view still waits for it, at any size, and stops once
  /// none does, as when rows scroll away.
  @Test func artworkStopsLoadingOnceNoViewWaits() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SilentArtworkServer.self]
    let store = ArtworkStore(cache: cache, configuration: configuration)
    let url = URL(string: "https://example.com/silent.jpeg")!

    let row = Task { await store.artwork(for: .init(url: url, side: 76, scale: 3)) }
    let header = Task { await store.artwork(for: .init(url: url, side: 132, scale: 3)) }
    try await SilentArtworkServer.wait { SilentArtworkServer.started.withLock { $0 } > 0 }
    row.cancel()
    try await Task.sleep(for: .milliseconds(300))
    #expect(SilentArtworkServer.stopped.withLock { $0 } == 0)

    header.cancel()
    try await SilentArtworkServer.wait { SilentArtworkServer.stopped.withLock { $0 } > 0 }
    #expect(SilentArtworkServer.started.withLock { $0 } == 1)
    #expect(SilentArtworkServer.stopped.withLock { $0 } == 1)
    #expect(await row.value == nil)
    #expect(await header.value == nil)
  }

  /// Artwork kept in memory is read without waiting, so a CarPlay list shows it as it shows
  /// its rows, and artwork shown at similar sizes, as on the Home shelf and in CarPlay, is
  /// made once.
  @Test func keptArtworkIsReadWithoutWaiting() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = URL(string: "https://example.com/artwork.jpeg")!
    let shelf = ArtworkStore.Request(url: url, side: 76, scale: 3)
    let carPlay = ArtworkStore.Request(url: url, side: 44, scale: 3)

    #expect(store.cachedArtwork(for: carPlay) == nil)
    let made = try #require(await store.artwork(for: shelf))
    #expect(store.cachedArtwork(for: carPlay)?.image === made.image)
  }

  /// Artwork's color is known from memory once it's made at any size, so a screen takes on
  /// the color in the same frame as it shows the artwork, wherever it shows it.
  @Test func keptArtworksColorIsReadWithoutWaiting() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = URL(string: "https://example.com/artwork.jpeg")!

    #expect(store.cachedTint(for: url) == nil)
    let made = try #require(await store.artwork(for: .init(url: url, side: 40, scale: 3)))
    #expect(made.tint != ArtworkStore.Artwork.fallbackTint)
    #expect(store.cachedTint(for: url) == made.tint)
    let larger = try #require(await store.artwork(for: .init(url: url, side: 220, scale: 3)))
    #expect(larger.tint == made.tint)
  }
}
