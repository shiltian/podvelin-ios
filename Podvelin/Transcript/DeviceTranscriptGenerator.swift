import AVFoundation
import Speech

enum DeviceTranscriptError: LocalizedError {
  case unsupportedLanguage
  case cannotReadAudio
  case modelUnavailable
  case generationFailed
  case missing
  case saveFailed

  var errorDescription: String? {
    switch self {
    case .unsupportedLanguage:
      "On-device transcription is unavailable for this language."
    case .cannotReadAudio:
      "Podvelin couldn’t read the episode’s audio. Try again."
    case .modelUnavailable:
      "Podvelin couldn’t prepare the speech model. Check your connection and try again."
    case .generationFailed:
      "The episode couldn’t be transcribed on this iPhone. Try again."
    case .missing:
      "This episode has no on-device transcript."
    case .saveFailed:
      "Podvelin couldn’t save the transcript. Check the available storage and try again."
    }
  }
}

/// Finds what's said in an episode's audio, with Apple's speech models on this iPhone.
enum DeviceTranscriptGenerator {
  static var isAvailable: Bool { SpeechTranscriber.isAvailable }

  /// Whether this iPhone can transcribe media: a file, or a stream that's kept as it plays.
  /// Audio of other streams can't be read.
  static func canTranscribe(_ audio: URL?) -> Bool {
    guard let audio, isAvailable else { return false }
    return audio.scheme == StreamCache.scheme
      || (audio.isFileURL && audio.pathExtension.lowercased() != "movpkg")
  }

  static var supportedLocales: [Locale] {
    get async { await SpeechTranscriber.supportedLocales }
  }

  /// The locale to transcribe a language in, such as the `en` or `en-us` a feed gives. A
  /// language without a region is heard as it's spoken where the iPhone is set to.
  static func locale(for language: String) async -> Locale? {
    let wanted = Locale(identifier: language)
    if wanted.region != nil,
      let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted)
    {
      return locale
    }
    let spoken = await supportedLocales.filter {
      $0.language.languageCode == wanted.language.languageCode
    }
    if let local = spoken.first(where: { $0.region == Locale.current.region }) { return local }
    return await SpeechTranscriber.supportedLocale(equivalentTo: wanted) ?? spoken.first
  }

  /// Installs a language's model unless it's there, and returns whether it is. The language
  /// stays reserved, since iOS removes models no app reserves, and downloads them again.
  static func prepareModel(for locale: Locale, mayDownload: Bool) async throws -> Bool {
    do {
      let module = module(for: locale)
      if await AssetInventory.status(forModules: [module]) == .installed { return true }
      guard mayDownload else { return false }
      let reserved = await AssetInventory.reservedLocales
      if reserved.count >= AssetInventory.maximumReservedLocales, !reserved.contains(locale) {
        await AssetInventory.release(reservedLocale: reserved[0])
      }
      try await AssetInventory.assetInstallationRequest(supporting: [module])?.downloadAndInstall()
      return true
    } catch {
      try Task.checkCancellation()
      throw DeviceTranscriptError.modelUnavailable
    }
  }

  /// What's said in a part of media, passage by passage as it's found. It ends without an
  /// error only once the whole part has been read.
  static func passages(
    in part: CMTimeRange, of asset: AVURLAsset, locale: Locale
  ) -> AsyncThrowingStream<TranscriptDocument.Passage, any Error> {
    AsyncThrowingStream { continuation in
      let task = Task(priority: .utility) {
        do {
          try await transcribe(part, of: asset, locale: locale) { continuation.yield($0) }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  private static func module(for locale: Locale) -> SpeechTranscriber {
    SpeechTranscriber(
      locale: locale, transcriptionOptions: [], reportingOptions: [],
      attributeOptions: [.audioTimeRange])
  }

  private static func transcribe(
    _ part: CMTimeRange, of asset: AVURLAsset, locale: Locale,
    onPassage: @escaping @Sendable (TranscriptDocument.Passage) -> Void
  ) async throws {
    let module = module(for: locale)
    guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
    else { throw DeviceTranscriptError.modelUnavailable }
    let analyzer = SpeechAnalyzer(
      modules: [module], options: .init(priority: .utility, modelRetention: .lingering))
    try await withTaskCancellationHandler {
      async let results: Void = report(module, to: onPassage)
      do {
        let audio = AssetAudio(asset: asset, part: part, format: format)
        if let end = try await analyzer.analyzeSequence(audio) {
          try await analyzer.finalizeAndFinish(through: end)
        } else {
          await analyzer.cancelAndFinishNow()
        }
        try await results
      } catch {
        await analyzer.cancelAndFinishNow()
        try Task.checkCancellation()
        throw error is DeviceTranscriptError ? error : DeviceTranscriptError.generationFailed
      }
    } onCancel: {
      Task { await analyzer.cancelAndFinishNow() }
    }
    try Task.checkCancellation()
  }

  private static func report(
    _ module: SpeechTranscriber, to onPassage: @Sendable (TranscriptDocument.Passage) -> Void
  ) async throws {
    for try await result in module.results where result.isFinal {
      onPassage(
        TranscriptDocument.Passage(
          text: String(result.text.characters),
          start: result.range.start.seconds,
          end: result.range.end.seconds))
    }
  }
}

/// A part of an asset's audio, read as the analyzer asks for it.
private struct AssetAudio: AsyncSequence, Sendable {
  let asset: AVURLAsset
  let part: CMTimeRange
  let format: AVAudioFormat

  func makeAsyncIterator() -> Iterator { Iterator(audio: self) }

  struct Iterator: AsyncIteratorProtocol {
    typealias Samples = AVAssetReaderOutput.Provider<
      CMReadySampleBuffer<CMSampleBuffer.DynamicContent>
    >

    let audio: AssetAudio
    private var reading: (reader: AVAssetReader, samples: Samples)?

    init(audio: AssetAudio) {
      self.audio = audio
    }

    mutating func next() async throws -> AnalyzerInput? {
      if reading == nil { reading = try await start() }
      guard let (reader, samples) = reading else { return nil }
      while let sample = try await samples.next() {
        if let buffer = CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(sample) {
          return AnalyzerInput(buffer: buffer)
        }
      }
      // Audio also ends when reading fails, as when the app is suspended.
      guard reader.status == .completed else { throw DeviceTranscriptError.cannotReadAudio }
      return nil
    }

    private func start() async throws -> (reader: AVAssetReader, samples: Samples) {
      guard let track = try await audio.asset.loadTracks(withMediaType: .audio).first else {
        throw DeviceTranscriptError.cannotReadAudio
      }
      let reader = try AVAssetReader(asset: audio.asset)
      reader.timeRange = audio.part
      let output = AVAssetReaderTrackOutput(track: track, outputSettings: audio.format.settings)
      let samples = reader.outputProvider(for: output)
      try reader.start()
      return (reader, samples)
    }
  }
}
