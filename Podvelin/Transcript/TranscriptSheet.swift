import AVFoundation
import SwiftUI

struct TranscriptSheet: View {
  let episode: PodcastEpisode
  let publisherEpisode: PodcastEpisode
  /// The episode's audio at hand: what the player loaded, or the download.
  let audio: AVURLAsset?
  /// How long the audio the player loaded is.
  let duration: TimeInterval?
  /// The language the show's feed gives.
  let language: String?
  let transcriber: Transcriber
  let position: @MainActor () -> TimeInterval?
  let onSeek: @MainActor (TimeInterval) -> Void
  /// Whether it shows in Now Playing, above the controls, which hide it again, rather than in
  /// a sheet.
  var inPlayer = false
  var store = TranscriptStore.shared

  @Environment(\.dismiss) private var dismiss
  @State private var content = Content.loading
  @State private var request = Request(.load(.automatic))
  @State private var deviceCopy = TranscriptStore.DeviceCopyAvailability.missing
  /// The language to generate a transcript in, when it's known and supported.
  @State private var spokenLanguage: String?
  @State private var showsGenerationOptions = false
  @State private var confirmsDeletion = false
  /// Whether Now Playing's search field shows.
  @State private var isSearching = false

  private enum Content {
    case loading
    case reading(TranscriptStore.Copy, TranscriptTimeline)
    case unavailable
    case failure(String)
  }

  private struct Request: Equatable {
    enum Operation: Equatable {
      case load(TranscriptSourceSelection, refresh: Bool = false)
      case delete
    }

    let operation: Operation
    private let id = UUID()

    init(_ operation: Operation) {
      self.operation = operation
    }
  }

  private var publisherSources: [EpisodeTranscriptSource] {
    TranscriptStore.preferredSources(from: publisherEpisode.transcriptSources)
  }

  private var edition: TranscriptMediaEdition { TranscriptMediaEdition(episode) }

  /// The transcript being made of this audio, which shows as it's made.
  private var making: DeviceTranscript? { transcriber.transcript(of: episode.id, in: edition) }

  private var hasDeviceCopy: Bool {
    deviceCopy != .missing || making?.passages.isEmpty == false
  }

  private var hasWholeDeviceCopy: Bool { making?.isComplete ?? (deviceCopy == .complete) }

  private var canGenerate: Bool { DeviceTranscriptGenerator.canTranscribe(audio?.url) }

  /// The transcript made before that's being read.
  private var readCopy: TranscriptStore.Copy? {
    if case .reading(let copy, _) = content { copy } else { nil }
  }

  private var readsPublisher: Bool { readCopy?.document.origin == .publisher }

  /// Whether a transcript shows, to search.
  private var isReading: Bool {
    if let making, !readsPublisher { making.document != nil } else { readCopy != nil }
  }

  private var offersOptions: Bool {
    TranscriptStore.offersTranscript(
      publisherSources: publisherEpisode.transcriptSources, audio: audio?.url,
      hasDeviceCopy: hasDeviceCopy)
  }

  var body: some View {
    let activeRequest = request
    let isMaking = making != nil
    Group {
      if inPlayer {
        VStack(spacing: 0) {
          if !isSearching || !isReading { playerHeading }
          mainContent
        }
      } else {
        NavigationStack {
          mainContent
            .navigationTitle("Transcript")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
              ToolbarItem(placement: .cancellationAction) {
                Button("Done", systemImage: "xmark") { dismiss() }
              }
              if offersOptions {
                ToolbarItem(placement: .primaryAction) {
                  optionsMenu
                }
              }
            }
        }
      }
    }
    // Reading along takes no touches, which would otherwise keep it awake.
    .keepsScreenAwake()
    .confirmationDialog(
      "Delete On-Device Transcript?", isPresented: $confirmsDeletion,
      titleVisibility: .visible
    ) {
      Button("Delete Transcript", role: .destructive) { request = Request(.delete) }
    }
    .sheet(isPresented: $showsGenerationOptions) {
      DeviceTranscriptOptions(suggestedLanguage: spokenLanguage) { locale in
        generate(in: locale.identifier)
      }
    }
    .task(id: activeRequest) {
      await perform(activeRequest)
    }
    .task {
      guard let language = language ?? publisherSources.first?.language else { return }
      spokenLanguage = await DeviceTranscriptGenerator.locale(for: language)?.identifier
    }
    .onChange(of: transcriber.failure) { _, failure in
      if let failure, failure.episodeID == episode.id { content = .failure(failure.message) }
    }
    // What was made goes on showing once it's no longer being made.
    .onChange(of: isMaking) { _, isMaking in
      if !isMaking, !readsPublisher, transcriber.failure?.episodeID != episode.id {
        request = Request(.load(.automatic))
      }
    }
  }

  /// In Now Playing, a heading of its own in place of a navigation bar, whose Search, as the
  /// system's search field, ignores taps there on a compact iPhone. Search sits in it, clear of
  /// the paragraphs below.
  private var playerHeading: some View {
    HStack(spacing: 0) {
      Text("Transcript")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
        .frame(maxWidth: .infinity, alignment: .leading)
      if isReading {
        Button("Search", systemImage: "magnifyingglass") { isSearching = true }
      }
      if offersOptions { optionsMenu }
    }
    .buttonStyle(PlayerRoundButtonStyle())
    .menuStyle(.button)
    .padding(.leading)
    .padding(.trailing, 8)
  }

  @ViewBuilder
  private var mainContent: some View {
    if let making, !readsPublisher {
      if let document = making.document {
        TranscriptReader(
          episodeTitle: episode.title, document: document,
          timeline: TranscriptTimeline(document.cues), isComplete: making.isComplete,
          canSeek: true, position: position, onSeek: onSeek, showsTitle: !inPlayer,
          playerSearch: inPlayer ? $isSearching : nil)
      } else {
        ProgressView("Generating transcript…")
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    } else {
      loadedContent
    }
  }

  @ViewBuilder
  private var loadedContent: some View {
    switch content {
    case .loading:
      ProgressView("Loading transcript…")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    case .reading(let copy, let timeline):
      TranscriptReader(
        episodeTitle: episode.title, document: copy.document, timeline: timeline,
        isComplete: copy.isComplete, canSeek: copy.canSeek, position: position, onSeek: onSeek,
        showsTitle: !inPlayer, playerSearch: inPlayer ? $isSearching : nil)
    case .unavailable:
      ContentUnavailableView {
        Label("No Transcript", systemImage: "text.quote")
      } description: {
        Text(unavailableDescription)
      } actions: {
        if canGenerate {
          // Now Playing's tint is white, as a prominent button's label is on its own.
          Button {
            generate()
          } label: {
            Text("Generate on This Device").foregroundStyle(PodvelinStyle.onAccent)
          }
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
    if audio != nil {
      return "This episode’s format is unavailable for on-device transcription."
    }
    return
      "The publisher hasn’t provided a transcript. Play or download the episode to create one on this device."
  }

  private var optionsMenu: some View {
    Menu("Transcript Options", systemImage: "ellipsis") {
      if !publisherSources.isEmpty {
        Section("Publisher") {
          if publisherSources.count > 1 {
            ForEach(publisherSources, id: \.url) { source in
              Button(sourceTitle(source)) { request = Request(.load(.publisher(source))) }
            }
          } else if !readsPublisher, hasDeviceCopy, let source = publisherSources.first {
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
        Section("On This Device") {
          if hasDeviceCopy {
            Button("Read On-Device Transcript", systemImage: "text.quote") {
              request = Request(.load(.onDevice))
            }
          }
          if canGenerate, !isGenerating {
            if !hasWholeDeviceCopy {
              Button(
                partLanguage == nil ? "Generate Transcript" : "Finish Transcript",
                systemImage: "waveform"
              ) {
                generate()
              }
            }
            Button("Choose Language…", systemImage: "globe") { showsGenerationOptions = true }
          }
          if let making, !making.isComplete {
            Button("Stop Generating", systemImage: "stop.circle") {
              transcriber.stop(episode.id)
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

  /// Whether the whole transcript is being made, rather than what plays.
  private var isGenerating: Bool {
    making?.isComplete == false && transcriber.job?.isRequested == true
  }

  /// The language of a transcript that's made in part, which is finished in the same one.
  private var partLanguage: String? {
    if let making { return making.isComplete ? nil : making.language }
    guard let readCopy, readCopy.document.origin == .onDevice, readCopy.canSeek,
      !readCopy.isComplete
    else { return nil }
    return readCopy.document.language
  }

  private func generate(in chosen: String? = nil) {
    guard let audio else { return }
    guard let language = chosen ?? partLanguage ?? spokenLanguage else {
      showsGenerationOptions = true
      return
    }
    content = .loading
    transcriber.request(
      Transcriber.Job(
        episodeID: episode.id, edition: edition, audio: audio, language: language,
        isRequested: true))
  }

  private func perform(_ request: Request) async {
    guard self.request == request, !Task.isCancelled else { return }
    do {
      let copy: TranscriptStore.Copy
      switch request.operation {
      case .load(let selection, let refresh):
        content = .loading
        copy = try await store.load(
          for: episode, publisherEpisode: publisherEpisode, lasting: duration,
          selection: selection, refresh: refresh)
      case .delete:
        try await transcriber.removeTranscript(of: episode.id)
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

    let availability = await store.deviceCopyAvailability(for: episode, lasting: duration)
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
              "Podvelin processes the episode on this device. iOS may download a language model from Apple."
            )
          }

          Section {
            Button("Generate Transcript") {
              onGenerate(selection)
              dismiss()
            }
          }
        } else if loaded {
          Text("No speech models are available on this device.")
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
