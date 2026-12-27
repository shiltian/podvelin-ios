import SwiftUI

struct PlayerBackdrop: View {
  static let base = Color(white: 0.05)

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
}
