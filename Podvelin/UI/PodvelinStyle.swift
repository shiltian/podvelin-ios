import SwiftUI
import UIKit

enum PodvelinStyle {
  static let accent = Color(
    uiColor: UIColor { traits in
      traits.userInterfaceStyle == .dark
        ? UIColor(red: 0.49, green: 0.88, blue: 0.74, alpha: 1)
        : UIColor(red: 0.04, green: 0.38, blue: 0.31, alpha: 1)
    })
  static let sidebarTint = Color(red: 0.03, green: 0.51, blue: 0.41)
  static let onAccent = Color(
    uiColor: UIColor { traits in
      traits.userInterfaceStyle == .dark
        ? UIColor(red: 0.036, green: 0.066, blue: 0.061, alpha: 1)
        : .white
    })
  static let background = Color(uiColor: .systemGroupedBackground)
  static let surface = Color(uiColor: .secondarySystemGroupedBackground)
  static let mint = Color(red: 0.78, green: 0.99, blue: 0.87)
  static let inset: CGFloat = 20

  static func time(_ seconds: TimeInterval) -> String {
    guard seconds.isFinite, seconds > 0 else { return "0:00" }
    let total = Int(min(seconds, 315_360_000))
    if total >= 3_600 {
      return String(format: "%d:%02d:%02d", total / 3_600, total / 60 % 60, total % 60)
    }
    return String(format: "%d:%02d", total / 60, total % 60)
  }

  /// When an episode came out: how long ago during its first week, such as "3d ago", then the
  /// day, with the year once it's another year's.
  static func releaseDate(_ date: Date, now: Date = .now) -> String {
    let age = now.timeIntervalSince(date)
    if age >= 0, age < 7 * 86_400 {
      return Date.AnchoredRelativeFormatStyle(
        anchor: date, allowedFields: [.day, .hour, .minute, .second], unitsStyle: .narrow
      ).format(now)
    }
    let sameYear = Calendar.current.isDate(date, equalTo: now, toGranularity: .year)
    return sameYear
      ? date.formatted(.dateTime.month(.abbreviated).day())
      : date.formatted(.dateTime.month(.abbreviated).day().year())
  }

  static func duration(
    _ seconds: TimeInterval, width: Duration.UnitsFormatStyle.UnitWidth = .abbreviated
  ) -> String {
    Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: width))
  }

  static func gain(_ decibels: Double) -> String {
    decibels.formatted(
      .number.sign(strategy: .always(includingZero: false)).precision(.fractionLength(0...1)))
      + " dB"
  }

  static func rate(_ rate: Double) -> String {
    rate.formatted(.number.precision(.fractionLength(0...2))) + "×"
  }
}

extension View {
  /// Keep the text and its trailing actions within reach, with the background still
  /// extending to the window edges.
  func podcastListWidth() -> some View {
    frame(maxWidth: 920)
      .frame(maxWidth: .infinity)
  }

  func podcastList() -> some View {
    listStyle(.plain)
      .scrollContentBackground(.hidden)
      .podcastListWidth()
      .background(Color(uiColor: .systemBackground).ignoresSafeArea())
  }
}

/// When an episode came out, redrawn each minute so "5m ago" stays true.
struct ReleaseDate<Content: View>: View {
  let date: Date?
  @ViewBuilder let content: (String?) -> Content

  var body: some View {
    if let date {
      TimelineView(.everyMinute) { context in
        content(PodvelinStyle.releaseDate(date, now: context.date))
      }
    } else {
      content(nil)
    }
  }
}

extension ReleaseDate where Content == Text? {
  init(_ date: Date?) {
    self.init(date: date) { $0.map { Text($0) } }
  }
}

struct SectionTitle: View {
  var title: LocalizedStringKey

  init(_ title: LocalizedStringKey) { self.title = title }

  var body: some View {
    Text(title)
      .font(.title2.weight(.semibold))
      .accessibilityAddTraits(.isHeader)
  }
}

struct InlineIssue: View {
  let title: LocalizedStringKey
  let detail: String
  var retry: (() -> Void)?

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Label(title, systemImage: "exclamationmark.circle")
        .font(.headline)
      Text(detail).font(.subheadline).foregroundStyle(.secondary)
      if let retry {
        Button("Try Again", action: retry)
          .buttonStyle(.bordered)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(16)
    .background(PodvelinStyle.surface, in: .rect(cornerRadius: 16))
  }
}

/// Says that a refresh failed, above what's already there.
struct RefreshIssue: View {
  let message: String

  var body: some View {
    Label(message, systemImage: "exclamationmark.circle")
      .font(.subheadline)
      .foregroundStyle(.secondary)
      .frame(maxWidth: .infinity, alignment: .leading)
  }
}

struct WaveMark: Shape {
  func path(in rect: CGRect) -> Path {
    let points: [(CGFloat, CGFloat)] = [
      (0, 0.63), (0.22, 0.63), (0.39, 0.08), (0.60, 0.93), (0.78, 0.43), (1, 0.43),
    ]
    var path = Path()
    path.addLines(points.map { CGPoint(x: rect.width * $0.0, y: rect.height * $0.1) })
    return path
  }
}

struct EpisodeMetadata: View {
  @Environment(PodvelinModel.self) private var model
  var episode: Episode
  /// What the page's play button plays, whose length its rows show.
  var target: PlaybackTarget

  var body: some View {
    let duration = EpisodePlaybackStatus.duration(
      of: episode, target: target, playback: model.playback)
    Text(
      [
        episode.publishedAt?.formatted(.dateTime.month(.abbreviated).day().year()),
        duration.map { PodvelinStyle.duration($0) },
      ].compactMap { $0 }.joined(separator: " · ")
    )
    .font(.footnote)
    .foregroundStyle(.secondary)
  }
}
