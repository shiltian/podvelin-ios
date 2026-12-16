import SwiftUI
import UIKit

struct TranscriptReader: View {
  let episodeTitle: String
  let document: TranscriptDocument
  let timeline: TranscriptTimeline
  let isComplete: Bool
  let canSeek: Bool
  let position: @MainActor () -> TimeInterval?
  let onSeek: @MainActor (TimeInterval) -> Void
  /// Whether it names the episode, which Now Playing does above it.
  var showsTitle = true

  @Environment(\.accessibilityReduceMotion) private var reducesMotion
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
  @State private var query = ""
  @State private var matches: [TranscriptDocument.Cue] = []
  @State private var following = true
  @State private var scrollTarget: Int?

  private var isFiltering: Bool {
    !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var body: some View {
    let cueLocation = timeline.cues(at: canSeek ? position() : nil)
    ScrollView {
      header
      LazyVStack(alignment: .leading, spacing: 6) {
        ForEach(isFiltering ? matches : document.cues) { cue in
          cueRow(cue, isActive: cue.id == cueLocation.active)
        }
      }
      .scrollTargetLayout()
      .padding(.horizontal)
      .padding(.bottom, 16)
    }
    .overlay {
      if isFiltering && matches.isEmpty {
        ContentUnavailableView.search(text: query)
      }
    }
    .scrollPosition(id: $scrollTarget, anchor: .center)
    .onScrollPhaseChange { _, phase in
      if phase == .interacting { following = false }
    }
    .onChange(of: cueLocation.nearby, initial: true) { _, cueID in
      guard following, !isFiltering, !voiceOverEnabled, let cueID else { return }
      scroll(to: cueID)
    }
    .onChange(of: query) {
      findMatches()
      if isFiltering { following = false }
    }
    .onChange(of: document.cues.count) { findMatches() }
    .searchable(text: $query, prompt: "Find in Transcript")
    .safeAreaInset(edge: .bottom) {
      if let currentCue = cueLocation.nearby, !isFiltering, !following || voiceOverEnabled {
        Button("Current Position", systemImage: "scope") {
          following = true
          scroll(to: currentCue)
        }
        .buttonStyle(.borderedProminent)
        .padding(.vertical, 8)
      }
    }
  }

  @ViewBuilder
  private var header: some View {
    if showsTitle || document.origin == .onDevice || !canSeek {
      headerContent
    }
  }

  private var headerContent: some View {
    VStack(alignment: .leading, spacing: 6) {
      if showsTitle {
        Text(episodeTitle)
          .font(.title2.weight(.semibold))
          .accessibilityAddTraits(.isHeader)
      }
      if document.origin == .onDevice {
        Text(isComplete ? "Generated on this iPhone" : "Generated on this iPhone so far")
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
      if !canSeek {
        Text("Timing unavailable for this audio version.")
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 24)
    .padding(.vertical, 14)
  }

  @ViewBuilder
  private func cueRow(_ cue: TranscriptDocument.Cue, isActive: Bool) -> some View {
    if canSeek, let start = cue.start {
      Button {
        onSeek(start)
      } label: {
        cueContent(cue, isActive: isActive)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityHint("Seek to this part of the episode")
      .accessibilityAddTraits(isActive ? .isSelected : [])
      .contextMenu {
        Button("Copy Text", systemImage: "doc.on.doc") {
          UIPasteboard.general.string = cue.text
        }
      }
    } else {
      cueContent(cue, isActive: false)
        .textSelection(.enabled)
    }
  }

  private func cueContent(_ cue: TranscriptDocument.Cue, isActive: Bool) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      if let speaker = cue.speaker, !speaker.isEmpty {
        Text(speaker)
          .font(.subheadline.weight(.semibold))
      }
      Text(cue.text)
        .font(.body)
        .foregroundStyle(.primary)
      if canSeek, let start = cue.start {
        Text(
          Duration.seconds(start).formatted(
            .time(pattern: start >= 3600 ? .hourMinuteSecond : .minuteSecond))
        )
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, 10)
    .padding(.horizontal, 12)
    .background {
      if isActive {
        RoundedRectangle(cornerRadius: 12)
          .fill(Color.accentColor.opacity(0.16))
          .strokeBorder(Color.accentColor.opacity(0.5), lineWidth: 1)
      }
    }
  }

  private func findMatches() {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    matches =
      term.isEmpty
      ? []
      : document.cues.filter {
        $0.text.localizedStandardContains(term)
          || $0.speaker?.localizedStandardContains(term) == true
      }
  }

  private func scroll(to cueID: Int) {
    if reducesMotion || voiceOverEnabled {
      scrollTarget = cueID
    } else {
      withAnimation(.easeInOut(duration: 0.28)) { scrollTarget = cueID }
    }
  }
}
