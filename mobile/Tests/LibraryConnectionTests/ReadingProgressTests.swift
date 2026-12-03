import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import LibraryConnection

final class ReadingProgressTests: XCTestCase {
    override func tearDown() { StubProtocol.handler=nil;super.tearDown() }
    private let version=String(repeating:"a",count:64)
    private func client() throws -> LibraryClient {
        let config=URLSessionConfiguration.ephemeral;config.protocolClasses=[StubProtocol.self]
        return try LibraryClient(address:"https://library.example/books",configuration:config)
    }
    private func signedIn() async throws -> LibraryClient {
        let connection=try client()
        StubProtocol.handler={ request in
            if request.url!.path.hasSuffix("listbooks") { return .init(url:request.url!,body:"{\"total\":0,\"totalNotFiltered\":0,\"rows\":[]}") }
            if request.httpMethod == "POST" { return .init(url:URL(string:"https://library.example/books/")!,body:"",type:"text/html") }
            return .init(url:request.url!,body:"<input name='csrf_token' value='reading-csrf'>",type:"text/html")
        }
        _=try await connection.signIn(username:"reader",password:"fixture")
        return connection
    }
    private func snapshot(format:String="EPUB",revision:Int=1) -> ReadingSnapshot {
        .init(bookUUID:"uuid",format:format,version:version,revision:revision,locator:format=="PDF" ? .init(page:3,pageCount:10,x:0.5,y:0.8) : .init(cfi:"epubcfi(/6/2!/4/2:1)"),progress:nil,updatedAt:1_000)
    }
    func testReadingWriteUsesProxyPrefixCSRFExplicitNullAndStableMutation() async throws {
        let connection=try await signedIn(), expected=snapshot()
        let upload=ReadingUpload(version:version,baseRevision:0,draft:.init(locator:expected.locator!,progress:nil))
        var mutations:[String]=[]
        StubProtocol.handler={ request in
            XCTAssertEqual(request.url!.path,"/books/api/mobile/v1/books/7/reading/EPUB")
            XCTAssertEqual(request.httpMethod,"PUT")
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-CSRFToken"),"reading-csrf")
            let value=try! JSONSerialization.jsonObject(with:request.httpBody!) as! [String:Any]
            XCTAssertTrue(value["progress"] is NSNull)
            mutations.append(value["mutation_id"] as! String)
            return .init(url:request.url!,body:String(decoding:try! JSONEncoder().encode(expected),as:UTF8.self))
        }
        let first=try await connection.saveReadingPosition(bookID:7,format:"EPUB",upload:upload)
        let retry=try await connection.saveReadingPosition(bookID:7,format:"EPUB",upload:upload)
        XCTAssertEqual(first,retry);XCTAssertEqual(mutations,[upload.mutation_id,upload.mutation_id])
    }
    func testReadingConflictRetainsAuthoritativePositionAndChangedFileIsDistinct() async throws {
        let connection=try await signedIn(), current=snapshot(format:"PDF")
        let upload=ReadingUpload(version:version,baseRevision:0,draft:.init(locator:current.locator!,progress:0.4))
        let currentJSON=String(decoding:try JSONEncoder().encode(current),as:UTF8.self)
        StubProtocol.handler={ .init(url:$0.url!,status:409,body:"{\"error\":\"progress_conflict\",\"current\":\(currentJSON)}") }
        do { _=try await connection.saveReadingPosition(bookID:7,format:"PDF",upload:upload);XCTFail() }
        catch ReadingSyncError.conflict(let remote) { XCTAssertEqual(remote,current) }
        StubProtocol.handler={ .init(url:$0.url!,status:409,body:"{\"error\":\"file_changed\"}") }
        do { _=try await connection.saveReadingPosition(bookID:7,format:"PDF",upload:upload);XCTFail() }
        catch ReadingSyncError.differentFile {}
    }
    func testExpiredCSRFRefreshRetriesTheSamePendingMutation() async throws {
        let connection=try await signedIn(), snapshot=snapshot()
        let upload=ReadingUpload(version:version,baseRevision:0,draft:.init(locator:snapshot.locator!,progress:nil))
        var writes=0
        StubProtocol.handler={ request in
            if request.httpMethod == "GET" {
                let body=String(decoding:try! JSONEncoder().encode(snapshot),as:UTF8.self)
                return .init(url:request.url!,body:String(body.dropLast())+",\"csrf_token\":\"refreshed-csrf\"}")
            }
            writes += 1
            if writes == 1 { return .init(url:request.url!,status:400,body:"CSRF expired",type:"text/html") }
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-CSRFToken"),"refreshed-csrf")
            let payload=try! JSONDecoder().decode(ReadingUpload.self,from:request.httpBody!)
            XCTAssertEqual(payload.mutation_id,upload.mutation_id)
            return .init(url:request.url!,body:String(decoding:try! JSONEncoder().encode(snapshot),as:UTF8.self))
        }
        _=try await connection.saveReadingPosition(bookID:7,format:"EPUB",upload:upload)
        XCTAssertEqual(writes,2)
    }

    func testPendingMutationAndLatestDraftSurviveRestartAndSeparateAccounts() throws {
        let suite="reading-tests-"+UUID().uuidString, defaults=UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let store=ReadingLocalStore(defaults:defaults)
        var state=ReadingLocalState();state.snapshot=snapshot()
        state.pending=ReadingUpload(version:version,baseRevision:1,draft:.init(locator:state.snapshot!.locator!,progress:0.3))
        state.draft = .init(locator:.init(cfi:"epubcfi(/6/4!/4/2:3)"),progress:0.5)
        store.save(state,key:"account-a|uuid|EPUB|hash")
        let restored=ReadingLocalStore(defaults:defaults).load(key:"account-a|uuid|EPUB|hash")
        XCTAssertEqual(restored.pending,state.pending);XCTAssertEqual(restored.draft,state.draft)
        XCTAssertNil(store.load(key:"account-b|uuid|EPUB|hash").pending)
        XCTAssertNil(store.load(key:"account-a|uuid|EPUB|newhash").draft)
    }
    func testPositionsRejectOutOfBoundsAndExecutableCFI() {
        XCTAssertTrue(snapshot().isValid);XCTAssertTrue(snapshot(format:"PDF").isValid)
        XCTAssertFalse(ReadingLocator(page:10,pageCount:10,x:0.5,y:0.5).isValid(format:"PDF"))
        XCTAssertFalse(ReadingLocator(page:0,pageCount:10,x:.infinity,y:0.5).isValid(format:"PDF"))
        XCTAssertFalse(ReadingLocator(cfi:"epubcfi(<script>)").isValid(format:"EPUB"))
        XCTAssertFalse(ReadingLocator(cfi:"epubcfi(/6/2)").isValid(format:"PDF"))
    }
}
