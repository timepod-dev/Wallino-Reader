import CoreData
import Factory
import Foundation
import Observation
import SharedLib
import WallabagKit

@Observable
final class AppSync {
    @ObservationIgnored
    @Injected(\.wallabagSession) private var session
    @ObservationIgnored
    @Injected(\.errorHandler) private var errorViewModel
    @ObservationIgnored
    @Injected(\.coreData) private var coreData
    @ObservationIgnored
    @CoreDataViewContext var coreDataContext: NSManagedObjectContext

    private(set) var inProgress = false
    private(set) var progress: Float = 0.0
    var lastFetchError: String?

    @ObservationIgnored
    private lazy var backgroundContext: NSManagedObjectContext = {
        let context = coreData.persistentContainer.newBackgroundContext()
        context.mergePolicy = NSOverwriteMergePolicy
        return context
    }()

    private var tags: [Int: Tag] = [:]

    /// Starts a sync unless one is already running. Runs only from the main
    /// actor so `inProgress` cannot be set twice by two overlapping calls.
    @MainActor
    func requestSync() {
        guard !inProgress else { return }

        inProgress = true
        progress = 0
        Task.detached(priority: .userInitiated) { [unowned self] in
            await synchronizeTags()
            let result = await synchronizeEntries()
            await purge(syncedIds: result.syncedIds)
            await processPendingContentRepairs(
                didSyncEntries: result.didSync,
                syncedIds: result.syncedIds
            )
            await synchronizeAnnotations()
            await processPendingAutoTags()
            await MainActor.run {
                self.inProgress = false
            }
        }
    }

    @MainActor
    private func processPendingAutoTags() async {
        if #available(iOS 26.0, macOS 26.0, *) {
            await AutoTagCoordinator().processPendingEntries()
        }
    }
}

// MARK: - Entry

extension AppSync {
    struct EntrySyncResult {
        let didSync: Bool
        let syncedIds: Set<Int>
    }

    @discardableResult
    func synchronizeEntries() async -> EntrySyncResult {
        let itemPerPages = WallabagUserDefaults.itemPerPageDuringSync
        let sequence = EntriesFetcher(session.kit, perPage: itemPerPages)
        var syncedIds: Set<Int> = []
        do {
            for try await data in sequence {
                let pageIds = await backgroundContext.perform { [unowned self] in
                    self.handleEntries(data.0)
                    return Set(data.0.map(\.id))
                }
                syncedIds.formUnion(pageIds)
                await MainActor.run {
                    self.progress = data.1
                }
                try await backgroundContext.perform { [unowned self] in
                    try self.backgroundContext.save()
                }
            }
            return EntrySyncResult(didSync: true, syncedIds: syncedIds)
        } catch {
            await MainActor.run {
                self.errorViewModel.setLast(.wallabagKitError(error))
            }
            return EntrySyncResult(didSync: false, syncedIds: syncedIds)
        }
    }

    private func handleEntries(_ wallabagEntries: [WallabagEntry]) {
        for wallabagEntry in wallabagEntries {
            if let entry = try? backgroundContext.fetch(Entry.fetchOneById(wallabagEntry.id)).first {
                update(entry, with: wallabagEntry)
            } else {
                insert(wallabagEntry)
            }
        }
    }

    private func insert(_ wallabagEntry: WallabagEntry) {
        let entry = Entry(context: backgroundContext)
        entry.hydrate(from: wallabagEntry)
        applyTag(from: wallabagEntry, to: entry)
    }

    private func update(_ entry: Entry, with wallabagEntry: WallabagEntry) {
        entry.hydrate(from: wallabagEntry)
        applyTag(from: wallabagEntry, to: entry)
    }

    private func purge(syncedIds: Set<Int>) async {
        guard !syncedIds.isEmpty else {
            return
        }

        await backgroundContext.perform { [unowned self] in
            let fetchRequest = Entry.fetchRequest()
            fetchRequest.predicate = NSPredicate(format: "NOT (id IN %@)", argumentArray: [Array(syncedIds)])

            do {
                let entriesToDelete = try self.backgroundContext.fetch(fetchRequest)
                for entryToDelete in entriesToDelete {
                    guard let entryToDelete = entryToDelete as? NSManagedObject else { fatalError() }

                    self.backgroundContext.delete(entryToDelete)
                }
                if self.backgroundContext.hasChanges {
                    try self.backgroundContext.save()
                }
            } catch {
                logger.error("Error in batch delete")
            }
        }
    }

    /// Finishes article repairs that the share extension could not complete,
    /// for example because iOS terminated the extension mid-fetch. Runs after
    /// the entry sync so the local entry exists, and keeps failures queued for
    /// the next app launch.
    @MainActor
    private func processPendingContentRepairs(didSyncEntries: Bool, syncedIds: Set<Int>) async {
        let pending = WallabagUserDefaults.pendingContentRepairEntryIds
        guard !pending.isEmpty else { return }

        var remaining: [Int] = []
        for id in pending {
            guard let entry = try? coreDataContext.fetch(Entry.fetchOneById(id)).first else {
                // A completed sync that did not return this id means the entry
                // no longer exists (for example the extension deleted it but
                // was terminated before clearing the marker).
                if didSyncEntries, !syncedIds.contains(id) {
                    continue
                }
                // Not synced yet (or the sync failed), retry next time.
                remaining.append(id)
                continue
            }

            guard ArticleContent.isUnusable(entry.content) || ArticleContent.isThin(entry.content) else { continue }

            do {
                try await session.repairContent(entry: entry)
                // Thin-but-readable content counts as repaired; only content that
                // is still unusable stays queued.
                if ArticleContent.isUnusable(entry.content) {
                    remaining.append(id)
                    lastFetchError = WallabagError.articleUnavailable.localizedDescription
                }
            } catch {
                remaining.append(id)
                lastFetchError = (error as? WallabagError)?.localizedDescription ?? error.localizedDescription
            }
        }

        WallabagUserDefaults.pendingContentRepairEntryIds = remaining
    }

    /// Re-fetches an entry. Tries wallabag's server-side reload first and, when
    /// that fails or still leaves the "content could not be retrieved" placeholder,
    /// falls back to fetching the article on the device and pushing the HTML.
    func refetch(entry: Entry) {
        Task {
            do {
                try await session.refresh(entry: entry)
            } catch {
                logger.info("Server reload failed for entry \(entry.id), falling back to device fetch")
            }

            let stillFailed = await MainActor.run {
                ArticleContent.isUnusable(entry.content) || ArticleContent.isThin(entry.content)
            }
            guard stillFailed else { return }

            do {
                try await session.repairContent(entry: entry)
                // A repair that leaves thin-but-readable content is a success:
                // the article is simply short (or wallabag's extraction trims it),
                // so it must not be reported as unavailable.
                let stillFailedAfterRepair = await MainActor.run {
                    ArticleContent.isUnusable(entry.content)
                }
                if stillFailedAfterRepair {
                    await MainActor.run {
                        self.lastFetchError = WallabagError.articleUnavailable.localizedDescription
                    }
                }
            } catch {
                await MainActor.run {
                    self.lastFetchError = (error as? WallabagError)?.localizedDescription ?? error.localizedDescription
                }
            }
        }
    }
}

// MARK: - Tag

extension AppSync {
    private func applyTag(from wallabagEntry: WallabagEntry, to entry: Entry) {
        let currentTags = entry.tags
        let newTagIds = Set(wallabagEntry.tags?.map { $0.id } ?? [])

        for wallabagTag in wallabagEntry.tags ?? [] where !currentTags.contains(where: { $0.id == wallabagTag.id }) {
            if let tag = self.tags[wallabagTag.id] {
                entry.tags.insert(tag)
            }
        }

        for tag in currentTags where !newTagIds.contains(tag.id) {
            entry.tags.remove(tag)
        }
    }

    private func fetchTags() async throws -> [WallabagTag] {
        let request = session.kit.request(for: WallabagTagEndpoint.get, withAuth: true)
        let (data, _) = try await URLSession.shared.data(for: request)
        return try session.kit.decoder.decode([WallabagTag].self, from: data)
    }

    private func synchronizeTags() async {
        do {
            let remoteTags = try await fetchTags()
            await backgroundContext.perform { [unowned self] in
                let remoteIds = Set(remoteTags.map(\.id))
                var fetchedTags: [Int: Tag] = [:]

                for wallabagTag in remoteTags {
                    if let tag = try? self.backgroundContext.fetch(Tag.fetchOneById(wallabagTag.id)).first {
                        fetchedTags[tag.id] = tag
                    } else {
                        let tag = Tag(context: self.backgroundContext)
                        tag.id = wallabagTag.id
                        tag.label = wallabagTag.label
                        tag.slug = wallabagTag.slug
                        fetchedTags[wallabagTag.id] = tag
                    }
                }

                // wallabag only returns tags that are still attached to at least one
                // entry. Anything else is unused on the server, so drop the local copy.
                let localTags = (try? self.backgroundContext.fetch(Tag.fetchRequestSorted())) ?? []
                for tag in localTags where !remoteIds.contains(tag.id) {
                    self.backgroundContext.delete(tag)
                }

                self.tags = fetchedTags
                try? self.backgroundContext.save()
            }
        } catch _ {}
    }
}

// MARK: - Annotation

extension AppSync {
    private func synchronizeAnnotations() async {
        let entryIds = await backgroundContext.perform { [unowned self] in
            (try? self.backgroundContext.fetch(Entry.fetchRequestSorted()))?.map(\.id) ?? []
        }

        for id in entryIds {
            let annotations: [WallabagAnnotation]
            do {
                annotations = try await session.kit.fetchAnnotations(for: id)
            } catch {
                continue
            }

            await backgroundContext.perform { [unowned self] in
                guard let entry = try? self.backgroundContext.fetch(Entry.fetchOneById(id)).first else {
                    return
                }
                self.applyAnnotations(annotations, to: entry)
            }
        }

        await backgroundContext.perform { [unowned self] in
            if self.backgroundContext.hasChanges {
                try? self.backgroundContext.save()
            }
        }
    }

    private func applyAnnotations(_ wallabagAnnotations: [WallabagAnnotation], to entry: Entry) {
        let currentAnnotations = entry.annotations
        let newIds = Set(wallabagAnnotations.map { $0.id })

        for wallabagAnnotation in wallabagAnnotations {
            if let existing = currentAnnotations.first(where: { $0.id == wallabagAnnotation.id }) {
                existing.hydrate(from: wallabagAnnotation)
            } else {
                let annotation = Annotation(context: backgroundContext)
                annotation.hydrate(from: wallabagAnnotation)
                annotation.entry = entry
            }
        }

        let annotationsToDelete = currentAnnotations.filter { !newIds.contains($0.id) }
        for annotation in annotationsToDelete {
            backgroundContext.delete(annotation)
        }
    }
}
