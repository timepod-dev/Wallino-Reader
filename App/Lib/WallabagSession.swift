import Combine
import CoreData
import Factory
import Foundation
import SharedLib
import WallabagKit

final class WallabagSession: ObservableObject {
    enum State {
        case unknown
        case connecting
        case connected
        case error(reason: String)
        case offline
    }

    @Published var state: State = .unknown
    @Injected(\.wallabagKit) var kit
    @CoreDataViewContext var coreDataContext: NSManagedObjectContext
    private var cancellable = Set<AnyCancellable>()

    func requestSession(clientId: String, clientSecret: String, username: String, password: String) async {
        kit.clientId = clientId
        kit.clientSecret = clientSecret
        kit.username = username
        kit.password = password

        do {
            let token = try await kit.requestTokenAsync()
            persist(token)
            logger.info("Wallabag session obtained via password grant, expiresIn=\(token.expiresIn)")
        } catch {
            handleSessionError(error)
        }
    }

    /// Refreshes the access token using the stored refresh token. This does not
    /// require the user password, so it also works when the password isn't
    /// available (e.g. keychain access failure).
    @discardableResult
    func refreshSession() async -> Bool {
        kit.clientId = WallabagUserDefaults.clientId
        kit.clientSecret = WallabagUserDefaults.clientSecret

        guard let refreshToken = WallabagUserDefaults.refreshToken, !refreshToken.isEmpty else {
            return false
        }

        do {
            let token = try await kit.requestTokenWithRefreshTokenAsync(refreshToken: refreshToken)
            persist(token)
            logger.info("Wallabag session refreshed via refresh token, expiresIn=\(token.expiresIn)")
            return true
        } catch {
            logger.error("Wallabag refresh-token request failed: \(String(describing: error))")
            return false
        }
    }

    private func persist(_ token: WallabagToken) {
        WallabagUserDefaults.accessToken = token.accessToken
        kit.accessToken = token.accessToken
        if !token.refreshToken.isEmpty {
            WallabagUserDefaults.refreshToken = token.refreshToken
            kit.refreshToken = token.refreshToken
        }
        state = .connected
    }

    private func handleSessionError(_ error: Error) {
        logger.error("Wallabag session request failed: \(String(describing: error))")
        guard let error = error as? WallabagKitError else {
            state = .error(reason: "Unknown error")
            return
        }
        switch error {
        case let WallabagKitError.jsonError(jsonError):
            state = .error(reason: jsonError.errorDescription)
        case WallabagKitError.invalidApiEndpoint:
            state = .error(reason: "Invalid api endpoint, check your host configuration")
        default:
            state = .error(reason: error.localizedDescription)
        }
    }

    @discardableResult
    func addEntry(url: String) async throws -> Entry {
        var wallabagEntry: WallabagEntry = try await kit.send(to: WallabagEntryEndpoint.add(url: url, title: nil, content: nil, tags: [], starred: false, archived: false))

        // Leave a marker before the repair runs, so a terminated app can finish
        // the fetch the next time it is opened.
        WallabagUserDefaults.enqueueContentRepair(wallabagEntry.id)

        // When the server cannot retrieve the article (anti-bot wall, paywall,
        // stale site config) or only received a teaser, fetch it on the device
        // and push the HTML back.
        if ArticleContent.isUnusable(wallabagEntry.content) || ArticleContent.isThin(wallabagEntry.content) {
            if let repaired = try? await repairContent(id: wallabagEntry.id, url: wallabagEntry.url ?? url) {
                wallabagEntry = repaired
            } else if ArticleContent.isUnusable(wallabagEntry.content) {
                // The server content is a fetching error, a JavaScript shell or a
                // block page and the device could not replace it, so do not leave
                // a broken entry behind. Thin-but-readable content is kept: the
                // article may simply be short.
                do {
                    try await performAuthenticated {
                        try await kit.delete(to: WallabagEntryEndpoint.delete(id: wallabagEntry.id))
                    }
                    WallabagUserDefaults.removeContentRepair(wallabagEntry.id)
                } catch {
                    // Keep the marker so a later launch can finish the repair.
                }
                throw WallabagError.articleUnavailable
            }
        }

        WallabagUserDefaults.removeContentRepair(wallabagEntry.id)

        let entry = Entry(context: coreDataContext)
        entry.hydrate(from: wallabagEntry)
        return entry
    }

    @discardableResult
    func addEntry(title: String, content: String, url: String) async throws -> Entry {
        let wallabagEntry: WallabagEntry = try await kit.send(
            to: WallabagEntryEndpoint.add(
                url: url,
                title: title,
                content: content,
                tags: [],
                starred: false,
                archived: false
            )
        )

        let entry = Entry(context: coreDataContext)
        entry.hydrate(from: wallabagEntry)
        return entry
    }

    /// Fetches the entry's article on the device and replaces the server-side
    /// content with the fetched HTML. Used as a fallback when wallabag's own
    /// fetch failed.
    func repairContent(entry: Entry) async throws {
        let (id, url) = await MainActor.run { (entry.id, entry.url) }
        guard let url, let repaired = try await repairContent(id: id, url: url) else {
            throw WallabagError.articleUnavailable
        }

        await MainActor.run {
            entry.hydrate(from: repaired)
        }
    }

    /// Fetches `url` on the device and PATCHes the given entry with the result.
    /// Returns the updated server entry, or `nil` when the device fetch failed.
    private func repairContent(id: Int, url: String) async throws -> WallabagEntry? {
        guard let article = try? await ArticleFetcher().fetch(url: url) else {
            return nil
        }

        var parameters: WallabagKit.Parameters = ["content": article.html]
        if let title = article.title, !title.isEmpty {
            parameters["title"] = title
        }

        let repaired = try await performAuthenticated {
            try await kit.send(to: WallabagEntryEndpoint.update(id: id, parameters: parameters))
        }

        logger.info("Repaired entry \(id) content on device (\(article.html.count) bytes)")
        return repaired
    }

    /// Updates the entry on the server. Takes the id rather than the managed
    /// object so callers can use it off the main queue.
    func update(entryId: Int, parameters: WallabagKit.Parameters) async throws {
        _ = try await kit.send(to: WallabagEntryEndpoint.update(id: entryId, parameters: parameters))
    }

    func delete(entryId: Int) async throws {
        _ = try await kit.send(to: WallabagEntryEndpoint.delete(id: entryId))
    }

    func add(tag: String, for entry: Entry) async throws {
        let wallabagEntry = try await performAuthenticated {
            try await kit.send(to: WallabagEntryEndpoint.addTag(tag: tag, entry: entry.id))
        }
        await MainActor.run {
            syncTag(for: entry, with: wallabagEntry)
        }
    }

    func refresh(entry: Entry) async throws {
        let wallabagEntry = try await performAuthenticated {
            try await kit.send(to: WallabagEntryEndpoint.reload(id: entry.id))
        }

        await MainActor.run {
            entry.hydrate(from: wallabagEntry)
        }
    }

    func add(annotation text: String, quote: String, ranges: [AnnotationRange], entryId: Int) async throws -> Int? {
        let wallabagAnnotation = try await performAuthenticated {
            try await kit.send(to: WallabagAnnotationEndpoint.add(entry: entryId, text: text, quote: quote, ranges: ranges))
        }

        return await MainActor.run {
            guard let entry = try? coreDataContext.fetch(Entry.fetchOneById(entryId)).first else {
                return nil
            }
            let annotation = Annotation(context: coreDataContext)
            annotation.hydrate(from: wallabagAnnotation)
            annotation.entry = entry
            try? coreDataContext.save()
            return annotation.id
        }
    }

    func update(annotation id: Int, text: String) async throws {
        let wallabagAnnotation = try await performAuthenticated {
            try await kit.send(to: WallabagAnnotationEndpoint.update(annotation: id, text: text))
        }

        await MainActor.run {
            guard let annotation = try? coreDataContext.fetch(Annotation.fetchOneById(id)).first else {
                return
            }
            annotation.text = wallabagAnnotation.text
            try? coreDataContext.save()
        }
    }

    func delete(annotation id: Int) async throws {
        try await performAuthenticated {
            try await kit.delete(to: WallabagAnnotationEndpoint.delete(annotation: id))
        }

        await MainActor.run {
            guard let annotation = try? coreDataContext.fetch(Annotation.fetchOneById(id)).first else {
                return
            }
            coreDataContext.delete(annotation)
            try? coreDataContext.save()
        }
    }

    #if DEBUG
        /// Debug-only helper: deletes every annotation both on the server and locally.
        /// Runs the network work in the background so the main queue is not blocked.
        func deleteAllAnnotations() async {
            let ids: [Int] = await MainActor.run {
                ((try? coreDataContext.fetch(Annotation.fetchRequestSorted())) ?? []).map(\.id)
            }

            for id in ids {
                try? await delete(annotation: id)
            }

            logger.info("Deleted all annotations (\(ids.count) total)")
        }
    #endif

    /// Runs an authenticated operation and, if it fails because the access token
    /// is missing/expired, re-authenticates once with the stored credentials and retries.
    @discardableResult
    private func performAuthenticated<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch let error as WallabagKitError where error.isAuthenticationFailure {
            logger.error("Wallabag authentication failure (\(String(describing: error))), refreshing session and retrying")
            let refreshed = await refreshSession()
            if !refreshed {
                await requestSession(
                    clientId: WallabagUserDefaults.clientId,
                    clientSecret: WallabagUserDefaults.clientSecret,
                    username: WallabagUserDefaults.login,
                    password: WallabagUserDefaults.password
                )
            }
            return try await operation()
        }
    }

    func delete(tag: Tag, for entry: Entry) async throws {
        let wallabagEntry = try await performAuthenticated {
            try await kit.send(to: WallabagEntryEndpoint.deleteTag(tagId: tag.id, entry: entry.id))
        }
        await MainActor.run {
            syncTag(for: entry, with: wallabagEntry)
        }
    }

    private func syncTag(for entry: Entry, with wallabagEntry: WallabagEntry) {
        let currentTags = entry.tags
        let newTagIds = Set(wallabagEntry.tags?.map { $0.id } ?? [])

        entry.objectWillChange.send()

        for wallabagTag in wallabagEntry.tags ?? [] where !currentTags.contains(where: { $0.id == wallabagTag.id }) {
            let tag: Tag
            if let existingTag = try? self.coreDataContext.fetch(Tag.fetchOneById(wallabagTag.id)).first {
                tag = existingTag
            } else {
                tag = Tag(context: self.coreDataContext)
                tag.id = wallabagTag.id
                tag.slug = wallabagTag.slug
                tag.label = wallabagTag.label
            }
            entry.tags.insert(tag)
        }

        for tag in currentTags where !newTagIds.contains(tag.id) {
            entry.tags.remove(tag)
        }

        try? coreDataContext.save()
    }

    /// try retrieve wallabag config (available on server 2.5)
    func config() async throws -> WallabagConfig? {
        try? await kit.send(to: WallabagConfigEndpoint.get)
    }
}
