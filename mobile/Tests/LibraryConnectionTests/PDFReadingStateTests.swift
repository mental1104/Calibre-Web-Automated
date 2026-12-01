import XCTest
@testable import LibraryConnection

final class PDFReadingStateTests: XCTestCase {
    func testProgressSurvivesStoreRecreationAndSeparatesFileVersions() throws {
        let suite = "pdf-reading-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = PDFReadingState(location: .init(page: 20, x: 0.5, y: 0.37), layout: .continuous, fit: .width)
        PDFReadingStateStore(defaults: defaults).save(state, identity: "account-book-original", pageCount: 251)
        let reopened = PDFReadingStateStore(defaults: defaults)
        XCTAssertEqual(reopened.load(identity: "account-book-original", pageCount: 251), state)
        XCTAssertNil(reopened.load(identity: "account-book-replaced", pageCount: 251))
        XCTAssertNil(reopened.load(identity: "other-account-book-original", pageCount: 251))
        XCTAssertNil(reopened.load(identity: "account-book-original", pageCount: 10))
    }
    func testRejectsInvalidAndFutureProgressWithoutReplacingLastGoodValue() throws {
        let suite = "pdf-reading-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PDFReadingStateStore(defaults: defaults)
        let good = PDFReadingState(location: .init(page: 0, x: 0.5, y: 0.5))
        store.save(good, identity: "book", pageCount: 5)
        for location in [PDFReadingLocation(page: -1, x: 0, y: 0), .init(page: 5, x: 0, y: 0), .init(page: 0, x: .nan, y: 0), .init(page: 0, x: 0, y: 1.1)] {
            store.save(.init(location: location), identity: "book", pageCount: 5)
            XCTAssertEqual(store.load(identity: "book", pageCount: 5), good)
        }
        var future = good; future.schema = 2
        defaults.set(try JSONEncoder().encode(future), forKey: "pdf.reading.v1.book")
        XCTAssertNil(store.load(identity: "book", pageCount: 5))
        defaults.set(Data("broken".utf8), forKey: "pdf.reading.v1.book")
        XCTAssertNil(store.load(identity: "book", pageCount: 5))
    }
    func testJumpRequiresWholePageInDocument() {
        XCTAssertEqual(PDFReadingState.pageNumber(" 251 ", pageCount: 251), 251)
        XCTAssertEqual(PDFReadingState.pageNumber("1", pageCount: 251), 1)
        for value in ["", "0", "252", "-1", "2.5", "abc"] { XCTAssertNil(PDFReadingState.pageNumber(value, pageCount: 251)) }
    }
}
