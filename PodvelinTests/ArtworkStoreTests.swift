import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import Podvelin

/// Serves one large uncompressed image.
private final class LargeArtworkServer: URLProtocol {
  static let image: Data = {
    let (width, height) = (2_400, 2_000)
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(
      data, UTType.tiff.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
  }()

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let response = HTTPURLResponse(
      url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "image/tiff", "Cache-Control": "max-age=3600"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
    client?.urlProtocol(self, didLoad: Self.image)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

struct ArtworkStoreTests {
  /// Artwork too large for the cache is kept scaled down, at a size beyond any it's shown
  /// at, so it isn't downloaded each time it's shown.
  @Test func oversizedArtworkIsKeptScaledDown() async throws {
    #expect(LargeArtworkServer.image.count > 12 * 1_024 * 1_024)
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = URLCache(
      memoryCapacity: 1_024 * 1_024, diskCapacity: 256 * 1_024 * 1_024, directory: directory)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [LargeArtworkServer.self]
    let store = ArtworkStore(cache: cache, configuration: configuration)
    let url = URL(string: "https://example.com/artwork.tiff")!

    let shown = try #require(await store.image(for: .init(url: url, maximumPixels: 300)))
    #expect(max(shown.width, shown.height) == 300)
    let kept = try #require(cache.cachedResponse(for: URLRequest(url: url)))
    #expect(kept.data.count < 1_024 * 1_024)
    let source = try #require(CGImageSourceCreateWithData(kept.data as CFData, nil))
    let properties = try #require(
      CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    #expect(properties[kCGImagePropertyPixelWidth] as? Int == 2_048)
  }

  /// Artwork kept in memory is read without waiting, so a CarPlay list shows it as it shows
  /// its rows, and artwork shown at similar sizes, as on the Home shelf and in CarPlay, is
  /// made once.
  @Test func keptArtworkIsReadWithoutWaiting() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = URLCache(
      memoryCapacity: 1_024 * 1_024, diskCapacity: 256 * 1_024 * 1_024, directory: directory)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [LargeArtworkServer.self]
    let store = ArtworkStore(cache: cache, configuration: configuration)
    let url = URL(string: "https://example.com/artwork.tiff")!
    let shelf = ArtworkStore.Request(url: url, side: 76, scale: 3)
    let carPlay = ArtworkStore.Request(url: url, side: 44, scale: 3)

    #expect(store.cachedImage(for: carPlay) == nil)
    let made = try #require(await store.image(for: shelf))
    #expect(store.cachedImage(for: carPlay) === made)
  }
}
