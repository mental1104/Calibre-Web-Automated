import XCTest
@testable import LibraryConnection

final class LocalizationTests: XCTestCase {
    func testEveryLocalizationHasAllKeysAndMatchingFormatArguments() throws {
        func strings(_ language:String) throws -> [String:String] {
            let path = try XCTUnwrap(L10n.bundle.path(forResource:"Localizable",ofType:"strings",inDirectory:nil,forLocalization:language))
            return try XCTUnwrap(PropertyListSerialization.propertyList(from:Data(contentsOf:URL(fileURLWithPath:path)),format:nil) as? [String:String])
        }
        let english = try strings("en")
        XCTAssertGreaterThan(english.count,150)
        let pattern = try NSRegularExpression(pattern:"%(?:[0-9]+\\$)?(?:lld|@)")
        func arguments(_ string:String) -> [String] { pattern.matches(in:string,range:NSRange(string.startIndex...,in:string)).map { (string as NSString).substring(with:$0.range) } }
        for language in ["zh-Hans","zh-Hant"] {
            let translated = try strings(language)
            XCTAssertEqual(Set(translated.keys),Set(english.keys))
            for (key,value) in translated { XCTAssertFalse(value.isEmpty,key); XCTAssertEqual(arguments(value),arguments(english[key]!),key) }
        }
        XCTAssertEqual(L10n.text("untouched-user-content-9C27"),"untouched-user-content-9C27")
    }
    func testLocalizedSourceKeysExistInTheSharedResourceTable() throws {
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let path = try XCTUnwrap(L10n.bundle.path(forResource:"Localizable",ofType:"strings",inDirectory:nil,forLocalization:"en"))
        let table = try XCTUnwrap(PropertyListSerialization.propertyList(from:Data(contentsOf:URL(fileURLWithPath:path)),format:nil) as? [String:String])
        let pattern = try NSRegularExpression(pattern:#"L10n\.(?:text|format)\("((?:\\.|[^"\\])*)""#)
        for directory in [root.appendingPathComponent("App"),root.appendingPathComponent("Sources/LibraryConnection")] {
            let enumerator = try XCTUnwrap(FileManager.default.enumerator(at:directory,includingPropertiesForKeys:nil))
            for case let file as URL in enumerator where file.pathExtension == "swift" {
                let source = try String(contentsOf:file,encoding:.utf8)
                for match in pattern.matches(in:source,range:NSRange(source.startIndex...,in:source)) {
                    let literal = (source as NSString).substring(with:match.range(at:1))
                    let key = try JSONDecoder().decode(String.self,from:Data(("\""+literal+"\"").utf8))
                    XCTAssertNotNil(table[key],"Missing localization in \(file.lastPathComponent): \(key)")
                }
            }
        }
    }
    func testLanguageMatchingUsesSystemPreferencesWithEnglishFallback() {
        let supported = ["en","zh-Hans","zh-Hant"]
        XCTAssertEqual(Bundle.preferredLocalizations(from:supported,forPreferences:["zh-CN"]).first,"zh-Hans")
        XCTAssertEqual(Bundle.preferredLocalizations(from:supported,forPreferences:["zh-TW"]).first,"zh-Hant")
        XCTAssertEqual(Bundle.preferredLocalizations(from:supported,forPreferences:["en-GB"]).first,"en")
        XCTAssertEqual(Bundle.preferredLocalizations(from:supported,forPreferences:["fr-FR"]).first,"en")
    }
    func testPluralCountsAndBookmarkTitlesPreserveUserData() throws {
        XCTAssertFalse(L10n.books(1).isEmpty)
        XCTAssertEqual(L10n.books(1),L10n.format("%lld book",Int64(1)))
        XCTAssertEqual(L10n.books(2),L10n.format("%lld books",Int64(2)))
        XCTAssertEqual(L10n.matches(1),L10n.format("%lld match",Int64(1)))
        let location = PDFReadingLocation(page:25,x:0.5,y:0.35)
        let generated = PDFBookmark(location:location,title:"Page 26",automaticTitle:true)
        XCTAssertEqual(generated.displayTitle,L10n.format("Page %lld",Int64(26)))
        let custom = PDFBookmark(location:location,title:"My own bookmark")
        XCTAssertEqual(custom.displayTitle,"My own bookmark")
        let userPageTitle = PDFBookmark(location:location,title:"Page 26",automaticTitle:false)
        XCTAssertEqual(userPageTitle.displayTitle,"Page 26")
        let legacy = try JSONDecoder().decode(PDFBookmark.self,from:Data("{\"id\":\"11111111-1111-4111-8111-111111111111\",\"location\":{\"page\":25,\"x\":0.5,\"y\":0.35},\"title\":\"Page 26\"}".utf8))
        XCTAssertEqual(legacy.displayTitle,L10n.format("Page %lld",Int64(26)))
        let reopened = try JSONDecoder().decode(PDFBookmark.self,from:JSONEncoder().encode(generated))
        XCTAssertTrue(reopened.automaticTitle == true)
        XCTAssertEqual(reopened.displayTitle,generated.displayTitle)
    }
}
