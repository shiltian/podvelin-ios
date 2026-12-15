import SwiftUI
import UIKit

/// What plays next, named as on Apple Podcasts: Queue holds the episodes you chose with Play
/// Next and Add to Queue, which play first, and Continue Playing what the show or playlist
/// plays after them.
struct QueueScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    let manual = model.playback.queue.queuedItems
    let next = model.playback.queue.continuation

    NavigationStack {
      List {
        if let episode = model.playback.currentEpisode {
          Section {
            VStack(alignment: .leading, spacing: 4) {
              Text(episode.title).font(.headline)
              Text(model.contextName(model.playback.context) ?? episode.showTitle)
                .font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
          } header: {
            Text("Now Playing")
          }
        }
        if !manual.isEmpty {
          Section {
            ForEach(manual) { QueueRow(item: $0) }
              .onMove(perform: model.playback.moveQueueItems)
              .onDelete { offsets in
                for offset in offsets {
                  model.playback.removeQueueItem(manual[offset].id)
                }
              }
          } header: {
            HStack {
              Text("Queue")
              Spacer()
              Button("Clear", action: model.playback.clearQueue)
                .font(.subheadline)
                .accessibilityLabel("Clear Queue")
            }
          }
        }
        if !next.isEmpty {
          Section("Continue Playing") {
            ForEach(next, id: \.id) { ContinuationRow(reference: $0) }
          }
        }
        if manual.isEmpty && next.isEmpty {
          ContentUnavailableView(
            "Queue Is Empty", systemImage: "list.bullet",
            description: Text("Add episodes using Play Next or Add to Queue.")
          )
        }
      }
      .navigationTitle("Queue")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        if !manual.isEmpty {
          ToolbarItem(placement: .topBarLeading) { EditButton() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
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
