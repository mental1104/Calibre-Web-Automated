import XCTest
@testable import LibraryConnection

final class PDFBookmarkTests: XCTestCase {
    func testBookmarksPersistRenameRemoveAndSeparateIdentities() throws {
        let suite = "bookmark-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
        let store = PDFBookmarkStore(defaults: defaults)
        var first = PDFBookmark(location: .init(page: 25,x:0.5,y:0.35),title:"Word counting")
        XCTAssertTrue(store.save([first],identity:"account-book-original",pageCount:251))
        let reopened = PDFBookmarkStore(defaults: defaults)
        XCTAssertEqual(reopened.load(identity:"account-book-original",pageCount:251),[first])
        XCTAssertTrue(reopened.load(identity:"other-account-book-original",pageCount:251).isEmpty)
        XCTAssertTrue(reopened.load(identity:"account-book-replaced",pageCount:251).isEmpty)
        first.title = "Revisit code"
        XCTAssertTrue(store.save([first],identity:"account-book-original",pageCount:251))
        XCTAssertEqual(reopened.load(identity:"account-book-original",pageCount:251).first?.title,"Revisit code")
        XCTAssertTrue(store.save([],identity:"account-book-original",pageCount:251))
        XCTAssertTrue(reopened.load(identity:"account-book-original",pageCount:251).isEmpty)
    }
    func testInvalidDuplicateAndObsoleteBookmarksAreIgnored() throws {
        let suite = "bookmark-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
        let store = PDFBookmarkStore(defaults: defaults)
        let valid = PDFBookmark(location:.init(page:2,x:0.5,y:0.5),title:"Good")
        let bad = [PDFBookmark(location:.init(page:100,x:0.5,y:0.5),title:"Outside"), .init(location:.init(page:0,x:0,y:2),title:"Bad point"), .init(location:.init(page:1,x:0,y:0),title:" ")]
        XCTAssertTrue(store.save([valid,valid] + bad,identity:"book",pageCount:5))
        XCTAssertEqual(store.load(identity:"book",pageCount:5),[valid])
        XCTAssertTrue(store.load(identity:"book",pageCount:2).isEmpty)
        defaults.set(Data("{\"schema\":2,\"bookmarks\":[]}".utf8),forKey:"pdf.bookmarks.v1.book")
        XCTAssertTrue(store.load(identity:"book",pageCount:5).isEmpty)
        defaults.set(Data("broken".utf8),forKey:"pdf.bookmarks.v1.book")
        XCTAssertTrue(store.load(identity:"book",pageCount:5).isEmpty)
    }
    func testHistorySkipsDuplicatesBoundsMemoryAndReturnsInReverseOrder() {
        var history = PDFReadingHistory()
        let same = PDFReadingLocation(page:0,x:0.5,y:0.5)
        history.remember(same,destination:same)
        XCTAssertTrue(history.locations.isEmpty)
        history.remember(same); history.remember(same)
        XCTAssertEqual(history.locations.count,1)
        for page in 1...40 { history.remember(.init(page:page,x:0.5,y:0.5)) }
        XCTAssertEqual(history.locations.count,32)
        XCTAssertEqual(history.pop()?.page,40)
        XCTAssertEqual(history.pop()?.page,39)
        for _ in 0..<30 { _ = history.pop() }
        XCTAssertNil(history.pop())
    }
}
