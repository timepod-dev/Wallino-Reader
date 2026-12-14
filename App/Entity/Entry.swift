import CoreData
import CoreSpotlight
import Foundation
import HTMLEntities
import SharedLib

// import MobileCoreServices
import WallabagKit

class Entry: NSManagedObject, Identifiable {}

extension Entry {
    @nonobjc class func fetchRequestSorted() -> NSFetchRequest<Entry> {
        let fetchRequest = NSFetchRequest<Entry>(entityName: "Entry")
        let sortDescriptor = NSSortDescriptor(key: "id", ascending: false)
        fetchRequest.sortDescriptors = [sortDescriptor]
        return fetchRequest
    }

    @nonobjc class func fetchOneById(_ id: Int) -> NSFetchRequest<Entry> {
        let fetchRequest = NSFetchRequest<Entry>(entityName: "Entry")
        fetchRequest.predicate = NSPredicate(format: "id == %ld", id)
        return fetchRequest
    }

    @NSManaged dynamic var content: String?
    @NSManaged dynamic var createdAt: Date?
    @NSManaged dynamic var domainName: String?
    @NSManaged dynamic var id: Int
    @NSManaged dynamic var isArchived: Bool
    @NSManaged dynamic var isStarred: Bool
    @NSManaged dynamic var previewPicture: String?
    @NSManaged dynamic var title: String?
    @NSManaged dynamic var updatedAt: Date?
    @NSManaged dynamic var url: String?
    @NSManaged dynamic var readingTime: Int
    @NSManaged dynamic var screenPosition: Float
    @NSManaged dynamic var tags: Set<Tag>
    @NSManaged dynamic var annotations: Set<Annotation>
}

extension Entry {
    var spotlightIdentifier: String {
        "\(Bundle.main.bundleIdentifier!).spotlight.\(Int(id))"
    }

    /* var searchableItemAttributeSet: CSSearchableItemAttributeSet {
         let searchableItemAttributeSet = CSSearchableItemAttributeSet(itemContentType: kUTTypeText as String)
         searchableItemAttributeSet.title = title
         searchableItemAttributeSet.contentDescription = content?.withoutHTML

         return searchableItemAttributeSet
     } */

    func hydrate(from article: WallabagEntry) {
        id = article.id
        title = article.title
        content = article.content
        createdAt = Date.fromISOString(article.createdAt)
        updatedAt = Date.fromISOString(article.updatedAt)
        domainName = article.domainName
        isArchived = article.isArchived.bool
        isStarred = article.isStarred.bool
        previewPicture = article.previewPicture
        url = article.url
        readingTime = article.readingTime ?? 0
    }

    func toggleArchive() {
        isArchived.toggle()
        objectWillChange.send()
    }

    func toggleStarred() {
        isStarred.toggle()
        objectWillChange.send()
    }

    /// Read progress as a fraction in 0.0...1.0.
    ///
    /// `screenPosition` used to store a pixel offset; values above 1.0 are
    /// legacy and are treated as unknown (reset to 0).
    var readProgress: Float {
        get {
            if screenPosition < 0 || screenPosition > 1 { return 0 }
            return screenPosition
        }
        set {
            screenPosition = min(1, max(0, newValue))
        }
    }

    var titleHtml: String {
        let escapedTitle = (title ?? "").htmlEscape()
        return "<h2>\(escapedTitle)</h2>"
    }

    var isContentUnavailable: Bool {
        // Only genuinely unusable content (a fetching-error placeholder, a
        // JavaScript-only shell, or an anti-bot block page) hides the reader.
        // `isThin` is a teaser heuristic for choosing a better fetch source, not
        // a verdict on the content: real articles can be shorter than the floor.
        ArticleContent.isUnusable(content)
    }
}
