import Foundation
import SwiftData

/// Reports saves, from any context, that change records of some models, for what's read from the
/// store off the main thread. It tells which records were deleted, on the thread that saves.
final class StoreChanges {
  private let observer: any NSObjectProtocol

  init(
    of models: [any PersistentModel.Type], in container: ModelContainer,
    onSave: @escaping @Sendable (_ deleted: Set<PersistentIdentifier>) -> Void
  ) {
    let entities = Set(models.map { Schema.entityName(for: $0) })
    observer = NotificationCenter.default.addObserver(
      forName: ModelContext.didSave, object: nil, queue: nil
    ) { [weak container] notification in
      guard let saved = notification.object as? ModelContext, saved.container === container else {
        return
      }
      func changed(_ key: ModelContext.NotificationKey) -> some Sequence<PersistentIdentifier> {
        (notification.userInfo?[key.rawValue] as? [PersistentIdentifier] ?? []).lazy
          .filter { entities.contains($0.entityName) }
      }
      let deleted = Set(changed(.deletedIdentifiers))
      if !deleted.isEmpty || changed(.insertedIdentifiers).contains(where: { _ in true })
        || changed(.updatedIdentifiers).contains(where: { _ in true })
      {
        onSave(deleted)
      }
    }
  }

  deinit {
    NotificationCenter.default.removeObserver(observer)
  }
}
