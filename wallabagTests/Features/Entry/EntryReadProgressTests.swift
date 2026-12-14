@testable import Wallino_Reader
import CoreData
import XCTest

final class EntryReadProgressTests: XCTestCase {
    private var container: NSPersistentContainer!
    private var context: NSManagedObjectContext!

    override func setUpWithError() throws {
        container = NSPersistentContainer(name: "wallabagStore")
        let description = NSPersistentStoreDescription()
        description.type = NSInMemoryStoreType
        container.persistentStoreDescriptions = [description]

        var loadError: Error?
        container.loadPersistentStores { _, error in
            loadError = error
        }
        if let loadError {
            throw loadError
        }

        context = container.viewContext
    }

    override func tearDownWithError() throws {
        context = nil
        container = nil
    }

    private func makeEntry() -> Entry {
        guard let entity = NSEntityDescription.entity(forEntityName: "Entry", in: context) else {
            fatalError("Missing Entry entity in the test model")
        }
        return Entry(entity: entity, insertInto: context)
    }

    func testReadProgressDefaultsToZero() {
        XCTAssertEqual(makeEntry().readProgress, 0)
    }

    func testReadProgressStoresFraction() {
        let entry = makeEntry()
        entry.readProgress = 0.42
        XCTAssertEqual(entry.readProgress, 0.42)
    }

    func testReadProgressClampsValuesAboveOne() {
        let entry = makeEntry()
        entry.readProgress = 1.5
        XCTAssertEqual(entry.readProgress, 1)
        XCTAssertEqual(entry.screenPosition, 1)
    }

    func testReadProgressClampsNegativeValues() {
        let entry = makeEntry()
        entry.readProgress = -0.5
        XCTAssertEqual(entry.readProgress, 0)
        XCTAssertEqual(entry.screenPosition, 0)
    }

    func testLegacyPixelOffsetReadsAsZero() {
        let entry = makeEntry()
        entry.screenPosition = 3200
        XCTAssertEqual(entry.readProgress, 0)
    }

    func testNegativeScreenPositionReadsAsZero() {
        let entry = makeEntry()
        entry.screenPosition = -10
        XCTAssertEqual(entry.readProgress, 0)
    }

    // MARK: - Content availability

    /// A real but short article is below the teaser floor, which must not hide it.
    func testShortArticleContentIsAvailable() {
        let entry = makeEntry()
        entry.content = "<p>" + String(repeating: "word ", count: 200) + "</p>"
        XCTAssertFalse(entry.isContentUnavailable)
    }

    func testFetchingErrorMessageContentIsUnavailable() {
        let entry = makeEntry()
        entry.content = "<p>wallabag can't retrieve contents for this article</p>"
        XCTAssertTrue(entry.isContentUnavailable)
    }

    func testBlockPageContentIsUnavailable() {
        let entry = makeEntry()
        entry.content = "Forbidden"
        XCTAssertTrue(entry.isContentUnavailable)
    }
}
