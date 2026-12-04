import XCTest
@testable import LibraryConnection

final class LocalLibraryStoreTests:XCTestCase {
    let a="11111111-1111-4111-8111-111111111111",b="22222222-2222-4222-8222-222222222222"
    func snapshot(owner:String="1",library:String="library-a",omit:Bool=false,reused:Bool=false) throws -> LibrarySnapshot {
        func book(_ id:Int,_ uuid:String,_ title:String,_ category:String)->[String:Any] {
            ["book":["id":id,"uuid":uuid,"title":title,"authors":"作者 Author"],"category":category,"favorite":false,"cover_version":"v1","has_cover":true,"description":"<p>离线元信息</p>","publishers":["Publisher"],"formats":[["name":"PDF","bytes":1024]],"metadata":["tags":["tag"],"languages":["zho"]]]
        }
        let uuid=reused ? "33333333-3333-4333-8333-333333333333":a
        var rows=[book(1,uuid,"书籍 A_100%","books")]
        if !omit {rows.append(book(2,b,"曲谱 Z","scores"))}
        let object:[String:Any]=["schema_version":1,"library_id":library,"owner_id":owner,"revision":String(repeating:"a",count:64),"generated_at":1,
          "categories":["categories":[["id":"books","count":1],["id":"scores","count":omit ? 0:1]],"can_edit":true,"can_admin":true],
          "books":rows,"shelves":[["number":7,"title":"智能列表","kind":"magicshelf","category":"books","members":[uuid],"rules":["condition":"AND","rules":[]]]]]
        return try JSONDecoder().decode(LibrarySnapshot.self,from:JSONSerialization.data(withJSONObject:object))
    }
    func file()->URL {FileManager.default.temporaryDirectory.appendingPathComponent("local-index-test-\(UUID().uuidString)/index.sqlite")}

    func testCompleteMetadataListsCoversAndSearchSurviveReopen() async throws {
        let location=file();defer{try? FileManager.default.removeItem(at:location.deletingLastPathComponent())}
        let store=try LocalLibraryStore(file:location),snapshot=try snapshot()
        try await store.apply(snapshot)
        let requests=try await store.coversToFetch();try await store.saveCover(requests[0],data:Data([1,2,3]))
        let reopened=try LocalLibraryStore(file:location)
        let state=try await reopened.state();XCTAssertEqual(state?.count,2)
        let list=try await reopened.shelves(category:.books,kind:.magicshelf);XCTAssertEqual(list.first?.title,"智能列表")
        let page=try await reopened.page(category:.books,shelf:list.first,query:"A_100%")
        XCTAssertEqual(page.total,1);XCTAssertEqual(page.books.first?.uuid,a)
        let detail=try await reopened.detail(snapshot.books[0].book);XCTAssertEqual(detail?.description,"离线元信息");XCTAssertEqual(detail?.formats.first?.name,"PDF")
        let cover=try await reopened.cover(id:requests[0].book.id);XCTAssertEqual(cover,Data([1,2,3]))
        let score=try await reopened.page(category:.scores);XCTAssertEqual(score.books.first?.uuid,b)
        let noMatch=try await reopened.page(category:.books,query:"A_999%");XCTAssertEqual(noMatch.total,0)
    }
    func testPendingChangesSurviveSyncAndNewerEditsCannotBeAcknowledgedByOldResponse() async throws {
        let location=file();defer{try? FileManager.default.removeItem(at:location.deletingLastPathComponent())}
        let store=try LocalLibraryStore(file:location),snapshot=try snapshot(),book=snapshot.books[0].book
        try await store.apply(snapshot);try await store.noteFavorite(book,value:true);try await store.noteAccess(book)
        let first=try await store.mutations(favorites:true)[0]
        try await store.apply(snapshot)
        let favorite=try await store.favorite(book);XCTAssertTrue(favorite)
        let access=try await store.mutations(favorites:false);XCTAssertEqual(access.count,1)
        try await Task.sleep(for:.milliseconds(2));try await store.noteFavorite(book,value:false)
        try await store.acknowledge(first)
        let remaining=try await store.mutations(favorites:true);XCTAssertEqual(remaining.first?.favorite,false)
    }
    func testUUIDReplacementDeletionAndLibraryIdentityDoNotInheritState() async throws {
        let location=file();defer{try? FileManager.default.removeItem(at:location.deletingLastPathComponent())}
        let store=try LocalLibraryStore(file:location),original=try snapshot()
        try await store.apply(original);try await store.noteFavorite(original.books[0].book,value:true)
        try await store.apply(snapshot(omit:true,reused:true))
        let old=try await store.detail(original.books[0].book);XCTAssertNil(old)
        let mutations=try await store.mutations(favorites:true);XCTAssertTrue(mutations.isEmpty)
        let removed=try await store.page(category:.scores);XCTAssertEqual(removed.total,0)
        let replacement=try await store.page(category:.books).books[0]
        try await store.noteFavorite(replacement,value:true)
        try await store.apply(snapshot(owner:"2",library:"other-library",omit:true,reused:true))
        let favorite=try await store.favorite(replacement);XCTAssertFalse(favorite)
    }
    func testInvalidGenerationDoesNotDestroyPreviousSnapshot() async throws {
        let location=file();defer{try? FileManager.default.removeItem(at:location.deletingLastPathComponent())}
        let store=try LocalLibraryStore(file:location),original=try snapshot()
        try await store.apply(original)
        var object=try JSONSerialization.jsonObject(with:JSONEncoder().encode(original)) as! [String:Any]
        object["books"]=[]
        let invalid=try JSONDecoder().decode(LibrarySnapshot.self,from:JSONSerialization.data(withJSONObject:object))
        do{try await store.apply(invalid);XCTFail("Partial generation accepted")}catch{}
        let state=try await store.state();XCTAssertEqual(state?.count,2)
    }
    func testAccountLocationsAreDistinct() {
        let server=URL(string:"https://library.example/prefix")!
        XCTAssertNotEqual(LocalLibraryStore.location(server:server,username:"a"),LocalLibraryStore.location(server:server,username:"b"))
    }
}
