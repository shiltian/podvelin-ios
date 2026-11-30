import SwiftUI

struct ShowSettingsScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @State private var gainDraft: Double?
  let show: PodcastShow

  var body: some View {
    NavigationStack {
      Form {
        Section {
          HStack(spacing: 12) {
            ShowArtwork(show: show, size: 48, corner: 10)
            VStack(alignment: .leading, spacing: 3) {
              Text(show.title).font(.headline)
              if !show.author.isEmpty {
                Text(show.author).font(.subheadline).foregroundStyle(.secondary)
              }
            }
          }
        }
        notifications
        order
        downloads
        playback
      }
      .disabled(!model.library.isLoaded)
      .navigationTitle("Show Settings")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
    .podvelinIssueAlert()
  }

  private var notifications: some View {
    let following = model.library.isFollowing(show)
    return Section {
      Toggle(
        "New Episode Notifications",
        isOn: Binding(
          get: { model.library.downloadSettings(for: show.id).notifyAfter != nil },
          set: { enabled in
            model.editDownloadSettings(for: show) {
              try await model.showAutomation.setNotifications(enabled, for: show.id)
            }
          })
      )
      .disabled(!following)
    } footer: {
      if !following { Text("Follow this show to receive new episode alerts.") }
    }
  }

  private var order: some View {
    Section("Episode Order") {
      OrderMenus(orders: model.library.orders(for: show), allowsManual: false) { field, order in
        model.editShowOrders(for: show) {
          try await model.library.setOrder(order, field: field, for: show)
        }
      }
      if model.library.hasCustomOrders(for: show) {
        Button("Use Default Order") {
          model.editShowOrders(for: show) { try await model.library.clearOrders(for: show) }
        }
      }
    }
  }

  private var downloads: some View {
    let library = model.library
    let settings = library.downloadSettings(for: show.id)
    let policy = settings.automatic?.policy ?? library.downloadDefaults.automatic.policy
    let following = library.isFollowing(show)
    return Section {
      NavigationLink {
        AutomaticDownloadSettingsScreen(
          selection: Binding(
            get: { library.downloadSettings(for: show.id).automatic?.policy },
            set: { policy in
              model.editDownloadSettings(for: show) {
                try await library.setAutomaticDownloadPolicy(policy, for: show.id)
              }
            }),
          appDefault: library.downloadDefaults.automatic.policy)
      } label: {
        LabeledContent("Automatic Downloads", value: policy.title)
      }
      .disabled(!following)

      NavigationLink {
        Form {
          Picker(
            "Remove Played Downloads",
            selection: Binding(
              get: { library.downloadSettings(for: show.id).removePlayed },
              set: { enabled in
                model.editDownloadSettings(for: show) {
                  try await library.setRemovePlayedDownloads(enabled, for: show.id)
                }
              })
          ) {
            Text("App Default (\(onOff(library.downloadDefaults.removePlayed)))").tag(nil as Bool?)
            Text("On").tag(true as Bool?)
            Text("Off").tag(false as Bool?)
          }
          .pickerStyle(.inline)
          .labelsHidden()
        }
        .navigationTitle("Remove Played Downloads")
      } label: {
        LabeledContent(
          "Remove Played Downloads", value: onOff(library.removesPlayedDownloads(for: show.id)))
      }
    } header: {
      Text("Offline Listening")
    } footer: {
      if !following {
        Text("Follow this show to turn on automatic downloads.")
      } else {
        Text(
          "Played automatic downloads are eligible for removal after 24 hours. Saved episodes and manual downloads are kept."
        )
      }
    }
  }

  private var playback: some View {
    let playback = model.playback
    let customGain = playback.showGain(for: show.id)
    return Section("Speed and Audio") {
      Picker(
        "Playback Speed",
        selection: Binding(
          get: { playback.showRate(for: show.id) },
          set: { playback.setShowRate($0, for: show.id) })
      ) {
        Text("App Default (\(PodvelinStyle.rate(playback.defaultRate)))").tag(nil as Double?)
        ForEach(PlaybackController.rates, id: \.self) { rate in
          Text(PodvelinStyle.rate(rate)).tag(rate as Double?)
        }
      }
      Toggle(
        "Custom Gain",
        isOn: Binding(
          get: { playback.showGain(for: show.id) != nil },
          set: { enabled in
            gainDraft = nil
            playback.setShowGain(enabled ? playback.defaultGain : nil, for: show.id)
          }))
      if customGain != nil {
        GainSlider(
          value: Binding(
            get: { gainDraft ?? playback.showGain(for: show.id) ?? playback.defaultGain },
            set: { value in
              if gainDraft == nil {
                playback.setShowGain(value, for: show.id)
              } else {
                gainDraft = value
              }
            }),
          onEditingChanged: { editing in
            if editing {
              gainDraft = playback.showGain(for: show.id) ?? playback.defaultGain
            } else if let gainDraft {
              playback.setShowGain(gainDraft, for: show.id)
              self.gainDraft = nil
            }
          })
      }
    }
    .disabled(!model.playbackRestored)
  }

  private func onOff(_ enabled: Bool) -> String {
    enabled ? String(localized: "On") : String(localized: "Off")
  }
}

struct AutomaticDownloadSettingsScreen: View {
  @Binding var selection: AutomaticDownloadPolicy?
  var appDefault: AutomaticDownloadPolicy?

  var body: some View {
    Form {
      Section {
        Picker("Download and Keep", selection: $selection) {
          if let appDefault {
            Text("App Default (\(appDefault.title))").tag(nil as AutomaticDownloadPolicy?)
          }
          ForEach(AutomaticDownloadPolicy.allCases) { policy in
            Text(policy.title).tag(policy as AutomaticDownloadPolicy?)
          }
        }
        .pickerStyle(.inline)
        .labelsHidden()
      } header: {
        Text("Download and Keep")
      } footer: {
        Text(
          "Limits apply to automatic downloads. All New Episodes starts with episodes released after you enable it. Saved episodes and manual downloads are kept."
        )
      }
    }
    .navigationTitle("Automatic Downloads")
  }
}
