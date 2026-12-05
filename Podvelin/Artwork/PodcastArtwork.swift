import SwiftUI

struct PodcastArtwork: View {
  private struct Loaded {
    let request: ArtworkStore.Request
    let artwork: ArtworkStore.Artwork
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
  /// Told the color of the artwork it shows once that's loaded, or nil when it has none, for
  /// screens that take on their artwork's color. They read the color of artwork already in
  /// memory from the store as they appear.
  var onTintChange: ((Color?) -> Void)? = nil

  @Environment(\.displayScale) private var displayScale
  @State private var loaded: Loaded?

  var body: some View {
    let request = request
    Color.clear
      .aspectRatio(aspectRatio, contentMode: .fit)
      .overlay {
        if let image = shownArtwork(for: request)?.image {
          GeometryReader { geometry in
            Image(decorative: image, scale: displayScale)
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
        if loaded?.request.url != request?.url || request == nil {
          loaded = nil
          onTintChange?(nil)
        }
        guard let request, loaded?.request != request else { return }
        guard let artwork = await ArtworkStore.shared.artwork(for: request), !Task.isCancelled
        else { return }
        loaded = Loaded(request: request, artwork: artwork)
        onTintChange?(artwork.tint)
      }
  }

  private var request: ArtworkStore.Request? {
    url.map { ArtworkStore.Request(url: $0, side: size ?? 520, scale: displayScale) }
  }

  /// The artwork loaded for this view, or else the artwork kept in memory, so artwork shown
  /// before shows at once when its view is made again, instead of after its placeholder.
  private func shownArtwork(for request: ArtworkStore.Request?) -> ArtworkStore.Artwork? {
    if let loaded, loaded.request.url == request?.url { return loaded.artwork }
    return request.flatMap { ArtworkStore.shared.cachedArtwork(for: $0) }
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
