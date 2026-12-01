import Foundation
import SwiftData

enum PodvelinStore {
  static var url: URL {
    URL.applicationSupportDirectory.appending(path: "Podvelin/Podvelin.store")
  }

  static func makeContainer(inMemory: Bool = false) throws -> ModelContainer {
    let schema = Schema(versionedSchema: PodvelinSchemaV1.self)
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

enum PodvelinMigrationPlan: SchemaMigrationPlan {
  static var schemas: [any VersionedSchema.Type] { [PodvelinSchemaV1.self] }
  static var stages: [MigrationStage] { [] }
}
