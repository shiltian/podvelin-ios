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
  /// Saves the changes made since the last save, or discards them when the store can't take
  /// them, so what's shown stays what's stored.
  func saveOrDiscard() throws {
    do {
      try save()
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
