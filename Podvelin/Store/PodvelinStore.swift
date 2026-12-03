import Foundation
import SwiftData

enum PodvelinStore {
  static var url: URL {
    URL.applicationSupportDirectory.appending(path: "Podvelin/Podvelin.store")
  }

  static func makeContainer(inMemory: Bool = false, at url: URL = url) throws -> ModelContainer {
    let schema = Schema(versionedSchema: PodvelinSchemaV2.self)
    let configuration: ModelConfiguration
    if inMemory {
      configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    } else {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      configuration = ModelConfiguration(schema: schema, url: url)
    }
    return try ModelContainer(
      for: schema, migrationPlan: PodvelinMigrationPlan.self, configurations: configuration)
  }
}

extension ModelContext {
  /// The first record a fetch finds, or nil when there's none or the store can't be read.
  func first<Model: PersistentModel>(_ descriptor: FetchDescriptor<Model>) -> Model? {
    try? fetch(descriptor).first
  }

  /// Makes and saves one edit, or undoes it when it can't be saved, so what's shown stays
  /// what's stored and trying again makes the same edit. Changes made earlier, such as a
  /// feed refresh's or playback progress, are saved first, so undoing leaves them alone; when
  /// even they can't be saved, the edit isn't made.
  ///
  /// Changes that mustn't be undone, such as those, are saved plainly: a save that fails
  /// keeps them for a later save.
  func commit<Result>(_ changes: () throws -> Result) throws -> Result {
    if hasChanges { try save() }
    do {
      let result = try changes()
      try save()
      return result
    } catch {
      rollback()
      throw error
    }
  }
}

enum PodvelinMigrationPlan: SchemaMigrationPlan {
  static var schemas: [any VersionedSchema.Type] {
    [PodvelinSchemaV1.self, PodvelinSchemaV2.self]
  }
  static var stages: [MigrationStage] {
    [.lightweight(fromVersion: PodvelinSchemaV1.self, toVersion: PodvelinSchemaV2.self)]
  }
}
