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
  /// In Now Playing, whether its own search field shows, which Search there opens: the
  /// system's doesn't take focus there on a compact iPhone.
  var playerSearch: Binding<Bool>?

  @Environment(\.accessibilityReduceMotion) private var reducesMotion
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
  @State private var query = ""
  @State private var matches: [TranscriptDocument.Cue] = []
  @State private var following = true
  @State private var scrollTarget: Int?
  /// Where playback is in the transcript.
  @State private var cueLocation = TranscriptTimeline.Location()
  @FocusState private var searchFocused: Bool

  private var isFiltering: Bool {
    !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var body: some View {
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
    .background {
      CueFollower(
        timeline: timeline, position: { canSeek ? position() : nil }, location: $cueLocation)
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
      guard isFiltering else { return }
      following = false
      // From the first match: the paragraph it showed may not be one of them.
      scrollTarget = matches.first?.id
    }
    .onChange(of: document.cues.count) { findMatches() }
    // Closing search in Now Playing goes back to where playback is.
    .onChange(of: playerSearch?.wrappedValue == true) { _, isSearching in
      guard !isSearching, let cueID = cueLocation.nearby else { return }
      following = true
      scroll(to: cueID)
    }
    .transcriptSearch($query, inPlayer: playerSearch, focus: $searchFocused)
    .safeAreaInset(edge: .bottom) {
      if let currentCue = cueLocation.nearby, !isFiltering, !following || voiceOverEnabled {
        Button {
          following = true
          scroll(to: currentCue)
        } label: {
          Label("Current Position", systemImage: "scope")
            .foregroundStyle(PodvelinStyle.onAccent)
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
        Text(isComplete ? "Generated on this device" : "Generated on this device so far")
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
        // In Now Playing, the keyboard gives the controls back.
        searchFocused = false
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

extension View {
  /// The system's search, or in Now Playing a field of the reader's own while it's searching.
  @ViewBuilder
  fileprivate func transcriptSearch(
    _ query: Binding<String>, inPlayer isSearching: Binding<Bool>?,
    focus: FocusState<Bool>.Binding
  ) -> some View {
    if let isSearching {
      VStack(spacing: 0) {
        if isSearching.wrappedValue {
          PlayerSearchField(query: query, isSearching: isSearching, focus: focus)
        }
        self
      }
    } else {
      searchable(text: query, prompt: "Find in Transcript")
    }
  }
}

/// Follows the playing time on its own, so the transcript is redrawn only as it reaches other
/// lines.
private struct CueFollower: View {
  let timeline: TranscriptTimeline
  let position: @MainActor () -> TimeInterval?
  @Binding var location: TranscriptTimeline.Location

  var body: some View {
    let current = timeline.cues(at: position())
    Color.clear.onChange(of: current, initial: true) { location = current }
  }
}

/// Search in Now Playing: a field that takes focus as it shows, and Close, which empties it.
private struct PlayerSearchField: View {
  @Binding var query: String
  @Binding var isSearching: Bool
  var focus: FocusState<Bool>.Binding

  var body: some View {
    HStack(spacing: 8) {
      HStack(spacing: 6) {
        Image(systemName: "magnifyingglass")
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
        TextField("Find in Transcript", text: $query)
          .focused(focus)
          .submitLabel(.search)
          .accessibilityAddTraits(.isSearchField)
      }
      .padding(.horizontal, 12)
      .frame(minHeight: 40)
      .background(.white.opacity(0.14), in: .capsule)
      Button("Close Search", systemImage: "xmark", action: close)
        .buttonStyle(PlayerRoundButtonStyle())
    }
    .padding(.leading)
    .padding(.trailing, 8)
    .onAppear { focus.wrappedValue = true }
    // Before the player's: escape closes search first.
    .accessibilityAction(.escape, close)
  }

  private func close() {
    query = ""
    isSearching = false
  }
}

/// Now Playing's round buttons, as its episode's options: a glyph in a small circle, in a touch
/// area of 44 points.
struct PlayerRoundButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .labelStyle(.iconOnly)
      .font(.body.weight(.bold))
      // Stays inside its circle at any text size.
      .dynamicTypeSize(...DynamicTypeSize.xxLarge)
      .frame(width: 30, height: 30)
      .background(.white.opacity(configuration.isPressed ? 0.3 : 0.18), in: .circle)
      .frame(width: 44, height: 44)
      .contentShape(.rect)
  }
}
