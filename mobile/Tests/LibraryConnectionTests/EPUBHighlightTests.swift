import XCTest
#if canImport(FoundationNetworking)
// Linux 验证共用协议时显式导入 HTTPURLResponse，Apple 平台继续使用 Foundation。
import FoundationNetworking
#endif
@testable import LibraryConnection

final class EPUBHighlightTests: XCTestCase {
    private func item(_ id: UUID=UUID(),color: String="yellow") -> EPUBHighlight { .init(id:id,cfi:"epubcfi(/6/2[chapter]!/4/2,/1:0,/1:12)",text:"Selected words",color:color) }
    func testIndependentAddsAndDeletesMergeWithoutLosingRemoteHighlights() throws {
        let original=item(),mine=item(),theirs=item()
        let merged=try EPUBHighlight.merge(base:[original],local:[mine],remote:[original,theirs])
        XCTAssertEqual(Set(merged.map(\.id)),Set([mine.id,theirs.id]))
    }
    func testReplayedAcceptedEditDoesNotDuplicateHighlight() throws {
        let added=item()
        let result=try EPUBHighlight.merge(base:[],local:[added],remote:[added])
        XCTAssertEqual(result,[added])
    }
    func testSameHighlightConcurrentColorEditsArePreservedAsConflict() {
        let id=UUID(),base=item(id),mine=item(id,color:"green"),theirs=item(id,color:"pink")
        XCTAssertThrowsError(try EPUBHighlight.merge(base:[base],local:[mine],remote:[theirs]))
    }
    func testDeleteVersusRemoteEditCannotSilentlyEraseRemoteEdit() {
        let id=UUID(),base=item(id),theirs=item(id,color:"blue")
        XCTAssertThrowsError(try EPUBHighlight.merge(base:[base],local:[],remote:[theirs]))
    }
    func testDuplicateIDsAndInvalidCFIsRejected() {
        let value=item()
        XCTAssertThrowsError(try EPUBHighlight.merge(base:[],local:[value,value],remote:[]))
        XCTAssertFalse(EPUBHighlight(id:UUID(),cfi:"<script>bad</script>",text:"x",color:"yellow").isValid)
    }
    func testOfflineEngineAssetsExistAndKeepBookScriptsDisabled() throws {
        let index=EPUBReaderAssets.index
        let html=try String(contentsOf:index)
        XCTAssertTrue(html.contains("allowScriptedContent:false"))
        for file in ["jszip.min.js","epub.min.js","highlights.js"] { XCTAssertTrue(FileManager.default.fileExists(atPath:index.deletingLastPathComponent().appendingPathComponent(file).path)) }
    }
    func testInlineOriginalEPUBRequiresItsOwnMIME() throws {
        let url=URL(string:"https://library.example/books/show/171/epub")!
        let login=URL(string:"https://library.example/books/login")!
        let valid=HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/epub+zip"])!
        XCTAssertNoThrow(try BookDownloadValidation.response(valid,requestURL:url,loginURL:login))
        let wrong=HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/pdf"])!
        XCTAssertThrowsError(try BookDownloadValidation.response(wrong,requestURL:url,loginURL:login))
    }

    func testPaperAndVerticalReadersHaveSeparateBundledEntryPoints() throws {
        let vertical=try String(contentsOf:EPUBReaderAssets.index)
        let paper=try String(contentsOf:EPUBReaderAssets.paper)
        XCTAssertNotEqual(EPUBReaderAssets.index,EPUBReaderAssets.paper)
        XCTAssertTrue(vertical.contains("flow:'scrolled-doc'"))
        XCTAssertTrue(paper.contains("flow:'paginated'"))
        XCTAssertTrue(paper.contains("allowScriptedContent:false"))
    }

}
