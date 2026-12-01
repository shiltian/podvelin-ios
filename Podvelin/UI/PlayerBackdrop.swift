import SwiftUI

struct PlayerBackdrop: View {
  static let base = Color(white: 0.05)
  nonisolated static let fallbackTint = Color(red: 0.16, green: 0.24, blue: 0.23)

  let artworkTint: Color

  var body: some View {
    Self.base
      .overlay {
        LinearGradient(
          stops: [
            .init(color: artworkTint, location: 0),
            .init(color: artworkTint.opacity(0.58), location: 0.46),
            .init(color: artworkTint.opacity(0.22), location: 1),
          ],
          startPoint: .topLeading,
          endPoint: .bottomTrailing
        )
      }
      .allowsHitTesting(false)
      .accessibilityHidden(true)
      .ignoresSafeArea()
  }

  nonisolated static func tint(from artwork: CGImage?) -> Color {
    let side = 16
    guard let artwork, let space = CGColorSpace(name: CGColorSpace.sRGB),
      let sample = CGContext(
        data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
        space: space,
        bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
          | CGImageAlphaInfo.premultipliedLast.rawValue
      ),
      let bytes = sample.data?.assumingMemoryBound(to: UInt8.self)
    else { return fallbackTint }

    sample.interpolationQuality = .medium
    sample.draw(artwork, in: CGRect(x: 0, y: 0, width: side, height: side))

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
