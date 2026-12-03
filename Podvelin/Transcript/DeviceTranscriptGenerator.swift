import AVFoundation
import Speech

enum DeviceTranscriptError: LocalizedError {
  case unsupportedDevice
  case unsupportedLanguage
  case cannotReadAudio
  case modelUnavailable
  case generationFailed
  case missing
  case busy
  case saveFailed

  var errorDescription: String? {
    switch self {
    case .unsupportedDevice:
      "On-device transcription is unavailable on this iPhone."
    case .unsupportedLanguage:
      "On-device transcription is unavailable for the selected language."
    case .cannotReadAudio:
      "Download this episode again to transcribe it on your iPhone."
    case .modelUnavailable:
      "Podvelin couldn’t prepare the speech model. Check your connection and try again."
    case .generationFailed:
      "The episode couldn’t be transcribed on this iPhone. Try again."
    case .missing:
      "This episode has no on-device transcript."
    case .busy:
      "A transcript is already being generated."
    case .saveFailed:
      "Podvelin couldn’t save the transcript. Check the available storage and try again."
    }
  }
}

enum DeviceTranscriptGenerator {
  static var isAvailable: Bool { SpeechTranscriber.isAvailable }

  /// Whether this iPhone can transcribe media: a downloaded file, not a stream's package.
  static func canTranscribe(_ audio: URL?) -> Bool {
    guard let audio, audio.isFileURL, audio.pathExtension.lowercased() != "movpkg" else {
      return false
    }
    return isAvailable
  }

  static var supportedLocales: [Locale] {
    get async { await SpeechTranscriber.supportedLocales }
  }

  static func generate(from url: URL, locale: Locale) async throws -> TranscriptDocument {
    guard isAvailable else { throw DeviceTranscriptError.unsupportedDevice }
    guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
      throw DeviceTranscriptError.unsupportedLanguage
    }
    guard url.isFileURL, let file = try? AVAudioFile(forReading: url), file.length > 0 else {
      throw DeviceTranscriptError.cannotReadAudio
    }

    let module = SpeechTranscriber(
      locale: locale, transcriptionOptions: [], reportingOptions: [],
      attributeOptions: [.audioTimeRange]
    )
    let reservedBeforeJob = await AssetInventory.reservedLocales.contains(locale)
    do {
      let document = try await transcribe(file, using: module, locale: locale)
      if !reservedBeforeJob { await AssetInventory.release(reservedLocale: locale) }
      return document
    } catch {
      if !reservedBeforeJob { await AssetInventory.release(reservedLocale: locale) }
      throw error
    }
  }

  private static func transcribe(
    _ file: AVAudioFile, using module: SpeechTranscriber, locale: Locale
  ) async throws -> TranscriptDocument {
    try Task.checkCancellation()
    do {
      if let installation = try await AssetInventory.assetInstallationRequest(supporting: [module])
      {
        try await installation.downloadAndInstall()
      }
    } catch {
      try Task.checkCancellation()
      throw DeviceTranscriptError.modelUnavailable
    }

    try Task.checkCancellation()
    let analyzer = SpeechAnalyzer(modules: [module])
    let passages = try await withTaskCancellationHandler {
      async let results = collect(from: module)
      do {
        guard let lastSample = try await analyzer.analyzeSequence(from: file) else {
          throw DeviceTranscriptError.cannotReadAudio
        }
        try await analyzer.finalizeAndFinish(through: lastSample)
        return try await results
      } catch {
        await analyzer.cancelAndFinishNow()
        try Task.checkCancellation()
        if let error = error as? DeviceTranscriptError { throw error }
        throw DeviceTranscriptError.generationFailed
      }
    } onCancel: {
      Task { await analyzer.cancelAndFinishNow() }
    }

    return try TranscriptDocument(
      origin: .onDevice, language: locale.identifier, passages: passages
    )
  }

  private static func collect(from module: SpeechTranscriber) async throws -> [TranscriptDocument
    .Passage]
  {
    var passages: [TranscriptDocument.Passage] = []
    for try await result in module.results where result.isFinal {
      try Task.checkCancellation()
      passages.append(
        TranscriptDocument.Passage(
          text: String(result.text.characters),
          start: result.range.start.seconds,
          end: result.range.end.seconds
        )
      )
    }
    return passages
  }
}
