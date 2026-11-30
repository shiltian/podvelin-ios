import SwiftUI

struct ShowArtwork: View {
  @Environment(PodvelinModel.self) private var model
  let show: PodcastShow
  let size: CGFloat
  let corner: CGFloat

  var body: some View {
    PodcastArtwork(url: model.artworkURL(for: show), title: show.title, size: size, corner: corner)
  }
}

struct PodcastArtwork: View {
  private struct LoadedArtwork {
    let request: ArtworkStore.Request
    let image: CGImage
  }

  private static let placeholderPalette = [
    Color(red: 0.12, green: 0.33, blue: 0.29),
    Color(red: 0.26, green: 0.23, blue: 0.43),
    Color(red: 0.44, green: 0.29, blue: 0.20),
    Color(red: 0.14, green: 0.29, blue: 0.42),
    Color(red: 0.46, green: 0.24, blue: 0.32),
  ]

  var url: URL?
  var title: String
  var size: CGFloat? = nil
  var corner: CGFloat = 12
  var aspectRatio: CGFloat = 1
  var onImageChange: ((CGImage?) -> Void)? = nil

  @Environment(\.displayScale) private var displayScale
  @State private var artwork: LoadedArtwork?

  var body: some View {
    let request = request
    Color.clear
      .aspectRatio(aspectRatio, contentMode: .fit)
      .overlay {
        if let artwork, artwork.request.url == request?.url {
          GeometryReader { geometry in
            Image(decorative: artwork.image, scale: displayScale)
              .resizable()
              .scaledToFill()
              .frame(width: geometry.size.width, height: geometry.size.height)
          }
        } else {
          placeholder
        }
      }
      .frame(width: size, height: size)
      .clipShape(.rect(cornerRadius: corner))
      .accessibilityHidden(true)
      .task(id: request) {
        guard !Task.isCancelled else { return }
        if artwork?.request.url != request?.url || request == nil {
          artwork = nil
          onImageChange?(nil)
        }
        guard let request, artwork?.request != request else { return }
        guard let image = await ArtworkStore.shared.image(for: request), !Task.isCancelled
        else { return }
        artwork = LoadedArtwork(request: request, image: image)
        onImageChange?(image)
      }
  }

  private var request: ArtworkStore.Request? {
    guard let url else { return nil }
    let pixels = ((size ?? 520) * displayScale).rounded(.up)
    let maximum = [128, 256, 512, 1_024].first { CGFloat($0) >= pixels } ?? 1_024
    return .init(url: url, maximumPixels: maximum)
  }

  private var placeholder: some View {
    let color = Self.placeholderColor(for: title)
    return ZStack {
      LinearGradient(
        colors: [color, color.opacity(0.84)], startPoint: .top, endPoint: .bottomTrailing)
      GeometryReader { geometry in
        let width = geometry.size.width
        WaveMark()
          .stroke(
            PodvelinStyle.mint.opacity(0.85),
            style: StrokeStyle(
              lineWidth: max(1.2, width * 0.038), lineCap: .round, lineJoin: .round)
          )
          .frame(width: width * 0.55, height: width * 0.34)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
  }

  static func placeholderColor(for title: String) -> Color {
    let index = title.utf8.prefix(64).reduce(0) { ($0 + Int($1)) % placeholderPalette.count }
    return placeholderPalette[index]
  }
}
