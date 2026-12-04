import Combine
import CoreData
import Factory
import Foundation
import SharedLib

final class CoreDataSync {
    private var objectsDidChangeCancellable: AnyCancellable?

    @Injected(\.appSync) private var appSync
    @Injected(\.wallabagSession) var wallabagSession
    @Injected(\.coreData) private var coreData

    init() {
        objectsDidChangeCancellable = NotificationCenter.default
            .publisher(for: .NSManagedObjectContextObjectsDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self else { return }
                // Only react to user edits on the view context. The background
                // sync context posts the same notification, but its objects
                // must never be touched on the main queue.
                guard let context = notification.object as? NSManagedObjectContext,
                      context === self.coreData.viewContext,
                      !self.appSync.inProgress
                else {
                    return
                }

                if let updatedObjs = notification.userInfo?[NSUpdatedObjectsKey] as? Set<NSManagedObject>, !updatedObjs.isEmpty {
                    self.updatedObjects(updatedObjs)
                }

                if let deletedObjs = notification.userInfo?[NSDeletedObjectsKey] as? Set<NSManagedObject>, !deletedObjs.isEmpty {
                    self.deletedObjects(deletedObjs)
                }
            }
    }

    private func deletedObjects(_ deletedObjects: Set<NSManagedObject>) {
        let entryIds = deletedObjects.compactMap { ($0 as? Entry)?.id }
        guard !entryIds.isEmpty else { return }

        Task {
            for entryId in entryIds {
                try await self.wallabagSession.delete(entryId: entryId)
            }
        }
    }

    private func updatedObjects(_ updatedObjects: Set<NSManagedObject>) {
        updatedObjects.forEach { [unowned self] object in
            var changedValues = object.changedValues()

            // MARK: ENTRY

            if let entry = object as? Entry {
                // skip tag and annotation relationship changes at this time
                changedValues.removeValue(forKey: "tags")
                changedValues.removeValue(forKey: "annotations")
                // Read progress is local only and must not trigger a server update.
                changedValues.removeValue(forKey: "screenPosition")
                guard !changedValues.isEmpty else { return }

                // Capture the values before leaving the main queue; the entry is
                // not thread-safe and must not be touched from the network task.
                let entryId = entry.id
                let isArchived = entry.isArchived
                let isStarred = entry.isStarred

                logger.debug("Push update entry \(entryId) to remote")
                Task {
                    try await self.wallabagSession.update(
                        entryId: entryId,
                        parameters:
                        [
                            "archive": isArchived.int,
                            "starred": isStarred.int,
                        ]
                    )
                }
            }

            // MARK: TAG
        }
    }
}
