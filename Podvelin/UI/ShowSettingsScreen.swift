import SwiftUI

struct ShowSettingsScreen: View {
  @Environment(PodvelinModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @Environment(\.openURL) private var openURL
  @Environment(\.scenePhase) private var scenePhase
  @State private var gainDraft: Double?
  @State private var notificationsDenied = false
  let show: Show

  var body: some View {
    NavigationStack {
      Form {
        Section {
          HStack(spacing: 12) {
            PodcastArtwork(url: show.artworkURL, title: show.title, size: 48, corner: 10)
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
        transcripts
      }
      .navigationTitle("Show Settings")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
    .podvelinIssueAlert()
    // They can be turned off, or on again, in Settings.
    .task(id: scenePhase) {
      if scenePhase == .active {
        notificationsDenied = await model.automation.notificationsAreDenied()
      }
    }
  }

  private var notifications: some View {
    let following = show.isFollowed
    return Section {
      Toggle(
        "New Episode Notifications",
        isOn: Binding(
          get: { show.notifiesAfter != nil },
          set: { enabled in
            model.editFeedSettings(for: show) {
              try await model.automation.setNotifications(enabled, for: show)
            }
          })
      )
      .disabled(!following)
    } footer: {
      if !following {
        Text("Follow this show to receive new episode alerts.")
      } else if notificationsDenied, show.notifiesAfter != nil,
        let settings = URL(string: UIApplication.openNotificationSettingsURLString)
      {
        VStack(alignment: .leading) {
          Text("Notifications are turned off for Podvelin.")
          Button("Open Settings") { openURL(settings) }
            .font(.footnote)
        }
      }
    }
  }

  private var order: some View {
    Section("Episode Order") {
      OrderMenus(orders: model.library.orders(for: show), allowsManual: false) { field, order in
        model.editShowOrders(for: show) {
          try model.library.setOrder(order, field: field, for: show)
        }
      }
      if model.library.hasCustomOrders(for: show) {
        Button("Use Default Order") {
          model.editShowOrders(for: show) { try model.library.clearOrders(for: show) }
        }
      }
    }
  }

  private var downloads: some View {
    let library = model.library
    let policy = show.automaticDownloads?.policy ?? library.downloadDefaults.automatic.policy
    let following = show.isFollowed
    return Section {
      NavigationLink {
        AutomaticDownloadSettingsScreen(
          selection: Binding(
            get: { show.automaticDownloads?.policy },
            set: { policy in
              model.editFeedSettings(for: show) {
                try library.setAutomaticDownloadPolicy(policy, for: show)
              }
            }),
          appDefault: library.downloadDefaults.automatic.policy)
      } label: {
        LabeledContent("Automatic Downloads", value: policy.title)
      }
      .disabled(!following)

      ShowSwitch(
        title: "Remove Played Downloads", appDefault: library.downloadDefaults.removePlayed,
        selection: Binding(
          get: { show.removesPlayedDownloads },
          set: { enabled in
            model.editFeedSettings(for: show) {
              try library.setRemovePlayedDownloads(enabled, for: show)
            }
          }))
    } header: {
      Text("Offline Listening")
    } footer: {
      if !following {
        Text("Follow this show to turn on automatic downloads.")
      } else {
        Text(
          "Played automatic downloads are eligible for removal after 24 hours. Saved or queued episodes and manual downloads are kept."
        )
      }
    }
  }

  private var playback: some View {
    let playback = model.playback
    let customGain = show.gain
    return Section("Speed and Audio") {
      Picker(
        "Playback Speed",
        selection: Binding(
          get: { show.playbackRate },
          set: { playback.setShowRate($0, for: show) })
      ) {
        Text("App Default (\(PodvelinStyle.rate(playback.defaultRate)))").tag(nil as Double?)
        ForEach(PlaybackController.rates, id: \.self) { rate in
          Text(PodvelinStyle.rate(rate)).tag(rate as Double?)
        }
      }
      Toggle(
        "Custom Gain",
        isOn: Binding(
          get: { show.gain != nil },
          set: { enabled in
            gainDraft = nil
            playback.setShowGain(enabled ? playback.defaultGain : nil, for: show)
          }))
      if customGain != nil {
        GainSlider(
          value: Binding(
            get: { gainDraft ?? show.gain ?? playback.defaultGain },
            set: { value in
              if gainDraft == nil {
                playback.setShowGain(value, for: show)
              } else {
                gainDraft = value
              }
            }),
          onEditingChanged: { editing in
            if editing {
              gainDraft = show.gain ?? playback.defaultGain
            } else if let gainDraft {
              playback.setShowGain(gainDraft, for: show)
              self.gainDraft = nil
            }
          })
      }
    }
  }

  private var transcripts: some View {
    let library = model.library
    return Section {
      ShowSwitch(
        title: "Automatic Transcripts", appDefault: library.transcribesByDefault,
        selection: Binding(
          get: { show.transcribesAutomatically },
          set: { enabled in
            model.perform { try library.setTranscribesAutomatically(enabled, for: show) }
          }))
    } footer: {
      Text(
        "Podvelin transcribes episodes on this device as they play, when their publisher has no transcript."
      )
    }
  }
}

/// A setting the show turns on or off, or leaves to the app.
private struct ShowSwitch: View {
  let title: LocalizedStringKey
  let appDefault: Bool
  @Binding var selection: Bool?

  var body: some View {
    NavigationLink {
      Form {
        Picker(title, selection: $selection) {
          Text("App Default (\(onOff(appDefault)))").tag(nil as Bool?)
          Text("On").tag(true as Bool?)
          Text("Off").tag(false as Bool?)
        }
        .pickerStyle(.inline)
        .labelsHidden()
      }
      .navigationTitle(title)
    } label: {
      LabeledContent(title, value: onOff(selection ?? appDefault))
    }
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
          "Limits apply to automatic downloads. All New Episodes starts with episodes released after you enable it. Saved or queued episodes and manual downloads are kept."
        )
      }
    }
    .navigationTitle("Automatic Downloads")
  }
}
