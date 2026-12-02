import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import Podvelin

/// Serves one large uncompressed image and counts the requests that reach it.
private final class LargeArtworkServer: URLProtocol {
  static let requests = Mutex(0)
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
    Self.requests.withLock { $0 += 1 }
    let response = HTTPURLResponse(
      url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "image/tiff", "Cache-Control": "max-age=3600"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Self.image)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

struct ArtworkStoreTests {
  /// Artwork too large to keep as published is scaled down once, kept, and shown at any
  /// size from then on without downloading it again.
  @Test func oversizedArtworkIsScaledDownAndKept() async throws {
    #expect(LargeArtworkServer.image.count > 12 * 1_024 * 1_024)
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [LargeArtworkServer.self]
    let store = ArtworkStore(
      directory: directory, session: URLSession(configuration: configuration))
    let url = URL(string: "https://example.com/artwork.tiff")!

    let small = try #require(await store.image(for: .init(url: url, maximumPixels: 300)))
    #expect(max(small.width, small.height) == 300)
    let large = try #require(await store.image(for: .init(url: url, maximumPixels: 4_096)))
    #expect(large.width == 2_048)
    #expect(LargeArtworkServer.requests.withLock { $0 } == 1)
  }
}
