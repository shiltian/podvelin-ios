import SwiftUI
import UIKit

struct QueueScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    let queue = model.playback.queue
    let manual = queue.filter(\.isManual)
    let next = queue.filter { !$0.isManual }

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
          Section("Added to Queue") {
            ForEach(manual) { queueRow($0) }
              .onMove(perform: model.playback.moveQueueItems)
              .onDelete { offsets in
                for offset in offsets {
                  model.playback.removeQueueItem(manual[offset].id)
                }
              }
          }
        }
        if !next.isEmpty {
          Section("Up Next") {
            ForEach(next) { queueRow($0) }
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

  private func queueRow(_ item: PlaybackQueueItem) -> some View {
    Button {
      model.playback.selectQueueItem(item.id)
    } label: {
      HStack(spacing: 12) {
        PodcastArtwork(
          url: item.entry.episode.artworkURL, title: item.entry.episode.showTitle, size: 40,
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

struct SettingsScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @State private var gainDraft: Double?

  var body: some View {
    NavigationStack {
      Form {
        Section {
          LabeledContent("Playback Speed") { RateMenu(usesDefault: true) }
          GainSlider(
            value: Binding(
              get: { gainDraft ?? model.playback.defaultGain },
              set: {
                if gainDraft == nil {
                  model.playback.setDefaultGain($0)
                } else {
                  gainDraft = $0
                }
              }
            ),
            onEditingChanged: { editing in
              if editing {
                gainDraft = model.playback.defaultGain
              } else if let gainDraft {
                model.playback.setDefaultGain(gainDraft)
                self.gainDraft = nil
              }
            }
          )
        } header: {
          Text("Playback Defaults")
        } footer: {
          Text("Shows can override the default speed and gain in Show Settings.")
        }
        .disabled(!model.playbackRestored)

        Section("Offline Listening") {
          NavigationLink {
            AutomaticDownloadSettingsScreen(
              selection: Binding(
                get: { model.library.downloadDefaults.automatic.policy },
                set: { policy in
                  guard let policy else { return }
                  model.editGlobalPreferences { $0.setAutomaticDownloads(policy) }
                }))
          } label: {
            LabeledContent(
              "Automatic Downloads", value: model.library.downloadDefaults.automatic.policy.title)
          }
          Toggle(
            "Remove Played Downloads",
            isOn: Binding(
              get: { model.library.downloadDefaults.removePlayed },
              set: { enabled in
                model.editGlobalPreferences { $0.setRemovePlayedDownloads(enabled) }
              }))
        }
        .disabled(!model.library.isLoaded)

        Section {
          showOrderPicker("Display Order", for: \.display)
          showOrderPicker("Playback Order", for: \.playback)
        } header: {
          Text("Default Show Order")
        } footer: {
          Text("By default new episodic shows play newest first. Serial shows play oldest first.")
        }

        Section {
          let orders = model.preferences.values.playlistOrders
          OrderMenus(orders: orders, allowsManual: true) { field, order in
            model.editGlobalPreferences { preferences in
              var next = preferences.values.playlistOrders
              next[keyPath: field.keyPath] = order
              preferences.setPlaylistOrders(next)
            }
          }
        } header: {
          Text("New Playlist Order")
        }

        if let url = URL(string: UIApplication.openSettingsURLString) {
          Section {
            Button("Open iPhone Settings", systemImage: "arrow.up.right") {
              Task { await UIApplication.shared.open(url) }
            }
          }
        }

        if let error = model.playback.persistenceError {
          Section {
            InlineIssue(title: "Playback Storage Unavailable", detail: error)
          }
        }
      }
      .navigationTitle("Settings")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
    .podvelinIssueAlert()
  }

  private func showOrderPicker(
    _ title: LocalizedStringKey,
    for field: WritableKeyPath<AppPreferences.ShowOrders, EpisodeOrder?>
  ) -> some View {
    Picker(
      title,
      selection: Binding(
        get: { model.preferences.values.showOrders[keyPath: field] },
        set: { selected in
          model.editGlobalPreferences { preferences in
            var orders = preferences.values.showOrders
            orders[keyPath: field] = selected
            preferences.setShowOrders(orders)
          }
        })
    ) {
      Text("By Show Type").tag(nil as EpisodeOrder?)
      Text(EpisodeOrder.newest.title).tag(EpisodeOrder.newest as EpisodeOrder?)
      Text(EpisodeOrder.oldest.title).tag(EpisodeOrder.oldest as EpisodeOrder?)
    }
  }
}
