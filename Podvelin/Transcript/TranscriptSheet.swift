import SwiftUI

struct TranscriptSheet: View {
  let episode: PodcastEpisode
  let publisherEpisode: PodcastEpisode
  let position: @MainActor () -> TimeInterval?
  let onSeek: @MainActor (TimeInterval) -> Void
  let localAudioURL: URL?
  let store: TranscriptStore

  @Environment(\.dismiss) private var dismiss
  @State private var content = Content.loading
  @State private var request = Request(.load(.automatic))
  @State private var deviceCopy = TranscriptStore.DeviceCopyAvailability.missing
  @State private var showsGenerationOptions = false
  @State private var confirmsDeletion = false

  private enum Content {
    case loading
    case generating
    case reading(TranscriptStore.Copy, TranscriptTimeline)
    case unavailable
    case failure(String)
  }

  private struct Request: Equatable {
    enum Operation: Equatable {
      case load(TranscriptSourceSelection, refresh: Bool = false)
      case generate(locale: Locale, audio: URL)
      case delete
    }

    let operation: Operation
    private let id = UUID()

    init(_ operation: Operation) {
      self.operation = operation
    }
  }

  init(
    episode: PodcastEpisode, publisherEpisode: PodcastEpisode,
    position: @escaping @MainActor () -> TimeInterval?,
    onSeek: @escaping @MainActor (TimeInterval) -> Void, localAudioURL: URL? = nil,
    store: TranscriptStore = .shared
  ) {
    self.episode = episode
    self.publisherEpisode = publisherEpisode
    self.position = position
    self.onSeek = onSeek
    self.localAudioURL = localAudioURL
    self.store = store
  }

  private var publisherSources: [EpisodeTranscriptSource] {
    TranscriptStore.preferredSources(from: publisherEpisode.transcriptSources)
  }

  private var hasDeviceCopy: Bool { deviceCopy != .missing }

  private var canGenerate: Bool { DeviceTranscriptGenerator.canTranscribe(localAudioURL) }

  private var isGenerating: Bool {
    if case .generating = content { return true }
    return false
  }

  var body: some View {
    let activeRequest = request
    NavigationStack {
      mainContent
        .navigationTitle("Transcript")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Done", systemImage: "xmark") { dismiss() }
          }
          if !isGenerating,
            TranscriptStore.offersTranscript(
              publisherSources: publisherEpisode.transcriptSources, localAudio: localAudioURL,
              hasDeviceCopy: hasDeviceCopy)
          {
            ToolbarItem(placement: .primaryAction) {
              optionsMenu
            }
          }
        }
        .confirmationDialog(
          "Delete On-Device Transcript?", isPresented: $confirmsDeletion,
          titleVisibility: .visible
        ) {
          Button("Delete Transcript", role: .destructive) { request = Request(.delete) }
        }
        .sheet(isPresented: $showsGenerationOptions) {
          DeviceTranscriptOptions(suggestedLanguage: publisherSources.first?.language) { locale in
            guard let localAudioURL else { return }
            request = Request(.generate(locale: locale, audio: localAudioURL))
          }
        }
    }
    .task(id: activeRequest) {
      await perform(activeRequest)
    }
    .onChange(of: TranscriptMediaEdition(episode).identifier) {
      // The media changed under the open transcript, so its times may no longer apply.
      content = .loading
      request = Request(.load(.automatic))
    }
  }

  @ViewBuilder
  private var mainContent: some View {
    switch content {
    case .loading:
      ProgressView("Loading transcript…")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    case .generating:
      VStack(spacing: 18) {
        ProgressView("Generating transcript…")
        Text("Keep Transcript open until it finishes.")
          .font(.subheadline)
          .foregroundStyle(.secondary)
        Button("Cancel", role: .cancel) { request = Request(.load(.automatic)) }
          .buttonStyle(.bordered)
      }
      .multilineTextAlignment(.center)
      .padding()
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    case .reading(let copy, let timeline):
      TranscriptReader(
        episodeTitle: episode.title, document: copy.document, timeline: timeline,
        canSeek: copy.canSeek, position: position, onSeek: onSeek
      )
    case .unavailable:
      ContentUnavailableView {
        Label("No Transcript", systemImage: "text.quote")
      } description: {
        Text(unavailableDescription)
      } actions: {
        if canGenerate {
          Button("Generate on This iPhone") { showsGenerationOptions = true }
            .buttonStyle(.borderedProminent)
        }
      }
    case .failure(let message):
      ContentUnavailableView {
        Label("Transcript Unavailable", systemImage: "text.quote")
      } description: {
        Text(message)
      } actions: {
        Button("Try Again") { request = Request(request.operation) }
          .buttonStyle(.bordered)
      }
    }
  }

  private var unavailableDescription: String {
    if canGenerate || !DeviceTranscriptGenerator.isAvailable {
      return "The publisher hasn’t provided a transcript for this episode."
    }
    if localAudioURL != nil {
      return "This downloaded format is unavailable for on-device transcription."
    }
    return
      "The publisher hasn’t provided a transcript. Download the episode to create one on this iPhone."
  }

  private var optionsMenu: some View {
    Menu("Transcript Options", systemImage: "ellipsis") {
      if !publisherSources.isEmpty {
        Section("Publisher") {
          if publisherSources.count > 1 {
            ForEach(publisherSources, id: \.url) { source in
              Button(sourceTitle(source)) { request = Request(.load(.publisher(source))) }
            }
          } else if case .reading(let copy, _) = content, copy.document.origin == .onDevice,
            let source = publisherSources.first
          {
            Button("Read Publisher Transcript") {
              request = Request(.load(.publisher(source)))
            }
          }
          Button("Reload from Publisher", systemImage: "arrow.clockwise") {
            let selection: TranscriptSourceSelection
            if case .load(.publisher(let source), _) = request.operation {
              selection = .publisher(source)
            } else {
              selection = .automatic
            }
            request = Request(.load(selection, refresh: true))
          }
        }
      }

      if canGenerate || hasDeviceCopy {
        Section("On This iPhone") {
          if hasDeviceCopy {
            Button("Read On-Device Transcript", systemImage: "text.quote") {
              request = Request(.load(.onDevice))
            }
          }
          if canGenerate, deviceCopy != .matchingEdition {
            Button("Generate Transcript", systemImage: "waveform") {
              showsGenerationOptions = true
            }
          }
          if hasDeviceCopy {
            Button("Delete On-Device Transcript", systemImage: "trash", role: .destructive) {
              confirmsDeletion = true
            }
          }
        }
      }
    }
  }

  private func sourceTitle(_ source: EpisodeTranscriptSource) -> String {
    let language = source.language.flatMap(Locale.current.localizedString(forIdentifier:))
    let format = TranscriptFormat.declared(by: source)?.label
    let title = [language, format].compactMap { $0 }.joined(separator: " · ")
    return title.isEmpty ? source.url.host ?? "Publisher Transcript" : title
  }

  private func perform(_ request: Request) async {
    guard self.request == request, !Task.isCancelled else { return }
    do {
      let copy: TranscriptStore.Copy
      switch request.operation {
      case .load(let selection, let refresh):
        content = .loading
        copy = try await store.load(
          for: episode, publisherEpisode: publisherEpisode, selection: selection, refresh: refresh)
      case .generate(let locale, let audio):
        content = .generating
        copy = try await store.generate(for: episode, localAudio: audio, locale: locale)
      case .delete:
        try await store.removeDeviceCopy(for: episode)
        guard self.request == request, !Task.isCancelled else { return }
        deviceCopy = .missing
        self.request = Request(.load(.automatic))
        return
      }
      guard self.request == request, !Task.isCancelled else { return }
      content = .reading(copy, TranscriptTimeline(copy.document.cues))
    } catch {
      guard self.request == request, !Task.isCancelled else { return }
      if let error = error as? TranscriptError, case .unavailable = error {
        content = .unavailable
      } else {
        content = .failure(error.localizedDescription)
      }
    }

    let availability = await store.deviceCopyAvailability(for: episode)
    if self.request == request, !Task.isCancelled {
      deviceCopy = availability
    }
  }
}

private struct DeviceTranscriptOptions: View {
  let suggestedLanguage: String?
  let onGenerate: (Locale) -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var locales: [Locale] = []
  @State private var selection: Locale?
  @State private var loaded = false

  var body: some View {
    NavigationStack {
      Form {
        if let selection {
          Section {
            Picker("Episode Language", selection: $selection) {
              ForEach(locales, id: \.identifier) { locale in
                Text(languageName(locale)).tag(Optional(locale))
              }
            }
          } footer: {
            Text(
              "Podvelin processes the downloaded episode on this iPhone. iOS may download a language model from Apple."
            )
          }

          Section {
            Button("Generate Transcript") {
              onGenerate(selection)
              dismiss()
            }
          }
        } else if loaded {
          Text("No speech models are available on this iPhone.")
            .foregroundStyle(.secondary)
        } else {
          ProgressView("Loading languages…")
        }
      }
      .navigationTitle("Generate Transcript")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
      }
    }
    .task {
      let supported = await DeviceTranscriptGenerator.supportedLocales
      guard !Task.isCancelled else { return }
      locales = supported.sorted {
        languageName($0).localizedStandardCompare(languageName($1)) == .orderedAscending
      }
      let wanted = Locale(identifier: suggestedLanguage ?? Locale.current.identifier)
      selection =
        locales.first { $0.identifier == wanted.identifier }
        ?? locales.first { $0.language.languageCode == wanted.language.languageCode }
        ?? locales.first
      loaded = true
    }
  }

  private func languageName(_ locale: Locale) -> String {
    Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
  }
}
