import SwiftUI
import UIKit

/// What plays next, named as on Apple Podcasts: Queue holds the episodes you chose with Play
/// Next and Add to Queue, which play first, and Continue Playing what the show or playlist
/// plays after them. Now Playing shows it in place of the artwork, above its controls.
struct QueueList: View {
  @Environment(PodvelinModel.self) private var model
  @State private var editMode = EditMode.inactive

  var body: some View {
    let manual = model.playback.queue.queuedItems
    let next = model.playback.queue.continuation

    List {
      if !manual.isEmpty {
        Section {
          ForEach(manual) { QueueRow(item: $0) }
            .onMove(perform: model.playback.moveQueueItems)
            .onDelete { offsets in
              for offset in offsets {
                model.playback.removeQueueItem(manual[offset].id)
              }
            }
            .listRowBackground(Color.clear)
        } header: {
          HStack(spacing: 8) {
            Text("Queue")
            Spacer()
            EditButton()
            Button("Clear", action: model.playback.clearQueue)
              .accessibilityLabel("Clear Queue")
          }
          .buttonStyle(HeaderButtonStyle())
        }
      }
      if !next.isEmpty {
        Section("Continue Playing") {
          ForEach(next, id: \.id) { ContinuationRow(reference: $0) }
            .listRowBackground(Color.clear)
        }
      }
      if manual.isEmpty && next.isEmpty {
        ContentUnavailableView(
          "Queue Is Empty", systemImage: "list.bullet",
          description: Text("Add episodes using Play Next or Add to Queue.")
        )
        .listRowBackground(Color.clear)
      }
    }
    .listStyle(.plain)
    .scrollContentBackground(.hidden)
    // Larger, a section heading alone fills the room the player's controls leave it.
    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    .environment(\.editMode, $editMode)
    .onChange(of: manual.isEmpty) { _, empty in
      if empty { editMode = .inactive }
    }
  }
}

/// A text button in a section heading, with the 44-point hit region Apple's guidelines give a
/// button, and room between its neighbor's text and its own.
private struct HeaderButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .foregroundStyle(.tint)
      .opacity(configuration.isPressed ? 0.4 : 1)
      .padding(.horizontal, 8)
      .frame(minWidth: 44, minHeight: 44)
      .contentShape(.rect)
  }
}

private struct ContinuationRow: View {
  @Environment(PodvelinModel.self) private var model
  let reference: PlaybackReference

  var body: some View {
    // Always one row, so the list doesn't read every episode to count its rows.
    VStack(spacing: 0) {
      if let item = model.playback.queue.item(for: reference) { QueueRow(item: item) }
    }
  }
}

private struct QueueRow: View {
  @Environment(PodvelinModel.self) private var model
  let item: PlaybackQueueItem

  var body: some View {
    Button {
      model.play(.queued(item))
    } label: {
      HStack(spacing: 12) {
        PodcastArtwork(
          url: item.entry.episode.effectiveArtworkURL, title: item.entry.episode.showTitle, size: 40,
          corner: 8)
        VStack(alignment: .leading, spacing: 3) {
          Text(item.entry.episode.title).font(.subheadline.weight(.semibold))
          Text(item.entry.episode.showTitle).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityHint("Plays this queue item")
  }
}

struct GainScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      Form {
        Section {
          GainSlider(
            value: Binding(get: { model.playback.gain }, set: model.playback.setGain)
          )
          .disabled(!model.playback.isGainAvailable)
          Button("Reset to 0 dB") { model.playback.setGain(0) }
            .disabled(!model.playback.isGainAvailable || model.playback.gain == 0)
        } header: {
          Text("Episode Gain")
        } footer: {
          Text(
            model.playback.gainLimitation
              ?? String(
                localized: "Adjusts the episode’s audio level independently of system volume."))
        }

        if let episode = model.playback.currentEpisode {
          Section(episode.showTitle) {
            Button("Save Gain for This Show") { model.playback.saveGainForCurrentShow() }
              .disabled(!model.playback.isGainAvailable)
            if model.playback.hasShowGainOverride {
              Button("Use Default Gain") { model.playback.clearGainForCurrentShow() }
            }
          }
        }
      }
      .navigationTitle("Gain")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
    .presentationDetents([.medium, .large])
  }
}

struct GainSlider: View {
  @Binding var value: Double
  var onEditingChanged: (Bool) -> Void = { _ in }

  var body: some View {
    let formatted = PodvelinStyle.gain(value)
    VStack(alignment: .leading, spacing: 8) {
      LabeledContent("Gain") {
        Text(formatted).font(.body.monospacedDigit())
      }
      Slider(
        value: $value, in: PlaybackController.gainRange, step: 0.5,
        onEditingChanged: onEditingChanged
      )
      .accessibilityLabel("Audio gain")
      .accessibilityValue(formatted)
    }
  }
}
