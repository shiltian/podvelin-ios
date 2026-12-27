import Foundation
import SwiftData
import Synchronization

enum PodvelinStore {
  static var url: URL {
    URL.applicationSupportDirectory.appending(path: "Podvelin/Podvelin.store")
  }

  /// The schema the app stores with.
  static var schema: Schema { Schema(versionedSchema: PodvelinSchemaV10.self) }

  static func makeContainer(inMemory: Bool = false, at url: URL = url) throws -> ModelContainer {
    let schema = schema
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
    [
      PodvelinSchemaV1.self, PodvelinSchemaV2.self, PodvelinSchemaV3.self, PodvelinSchemaV4.self,
      PodvelinSchemaV5.self, PodvelinSchemaV6.self, PodvelinSchemaV7.self, PodvelinSchemaV8.self,
      PodvelinSchemaV9.self, PodvelinSchemaV10.self,
    ]
  }
  static var stages: [MigrationStage] {
    [
      .lightweight(fromVersion: PodvelinSchemaV1.self, toVersion: PodvelinSchemaV2.self),
      oneUpNext,
      .lightweight(fromVersion: PodvelinSchemaV3.self, toVersion: PodvelinSchemaV4.self),
      languages,
      .lightweight(fromVersion: PodvelinSchemaV5.self, toVersion: PodvelinSchemaV6.self),
      .lightweight(fromVersion: PodvelinSchemaV6.self, toVersion: PodvelinSchemaV7.self),
      chosenFilters,
      .lightweight(fromVersion: PodvelinSchemaV8.self, toVersion: PodvelinSchemaV9.self),
      .lightweight(fromVersion: PodvelinSchemaV9.self, toVersion: PodvelinSchemaV10.self),
    ]
  }

  /// Play Next items gathered from every context, the active one's first, on their way
  /// into the one Up Next.
  private static let queued = Mutex<[PlaybackReference]>([])

  /// Gathers every context's own Play Next items into one Up Next.
  private static var oneUpNext: MigrationStage {
    .custom(
      fromVersion: PodvelinSchemaV2.self, toVersion: PodvelinSchemaV3.self,
      willMigrate: { context in
        let records = try context.fetch(FetchDescriptor<PodvelinSchemaV2.PlaybackContextRecord>())
        let ordered = records.sorted {
          ($0.isActive ? 0 : 1, $1.state.updatedAt) < ($1.isActive ? 0 : 1, $0.state.updatedAt)
        }
        queued.withLock { $0 = ordered.flatMap(\.state.inserted) }
      },
      didMigrate: { context in
        context.insert(PodvelinSchemaV3.UpNextRecord(items: queued.withLock { $0 }))
        try context.save()
        queued.withLock { $0 = [] }
      })
  }

  /// Followed shows keep listing what they listed: earlier versions stored All Episodes as no
  /// filter, which now lists a followed show's unplayed episodes. Other shows list all of
  /// theirs either way, and once followed, their unplayed ones, as newly followed shows do.
  private static var chosenFilters: MigrationStage {
    .custom(
      fromVersion: PodvelinSchemaV7.self, toVersion: PodvelinSchemaV8.self, willMigrate: nil,
      didMigrate: { context in
        let followed = FetchDescriptor<PodvelinSchemaV8.Show>(
          predicate: #Predicate { $0.followedAt != nil })
        for show in try context.fetch(followed) where show.chosenEpisodeFilter == nil {
          show.chosenEpisodeFilter = .all
        }
        try context.save()
      })
  }

  /// Feeds are read in full again, so stored shows get their languages, and the episodes of
  /// the first versions their seasons, numbers, and types.
  private static var languages: MigrationStage {
    .custom(
      fromVersion: PodvelinSchemaV4.self, toVersion: PodvelinSchemaV5.self, willMigrate: nil,
      didMigrate: { context in
        for show in try context.fetch(FetchDescriptor<PodvelinSchemaV5.Show>()) {
          show.etag = nil
          show.lastModified = nil
        }
        try context.save()
      })
  }
}
