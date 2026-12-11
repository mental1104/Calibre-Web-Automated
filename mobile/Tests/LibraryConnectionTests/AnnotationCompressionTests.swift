import Foundation
import XCTest
@testable import LibraryConnection

final class AnnotationCompressionTests: XCTestCase {
    func testGzipPreservesBinaryArchivesAndSVGExactly() throws {
        let data = Data((0..<260_000).map { UInt8(truncatingIfNeeded:$0) })
        let compressed = try AnnotationCompression.gzip(data)
        XCTAssertEqual(Array(compressed.prefix(2)),[0x1f,0x8b])
        XCTAssertLessThan(compressed.count,data.count/10)
        XCTAssertEqual(try AnnotationCompression.gunzip(compressed),data)
        XCTAssertEqual(try AnnotationCompression.gzip(data),compressed)
        XCTAssertEqual(try AnnotationCompression.gunzip(AnnotationCompression.gzip(Data())),Data())
    }
    func testDamagedAndOversizedStreamsAreRejected() throws {
        let compressed=try AnnotationCompression.gzip(Data(repeating:65,count:100_000))
        XCTAssertThrowsError(try AnnotationCompression.gunzip(compressed,limit:1000))
        XCTAssertThrowsError(try AnnotationCompression.gunzip(compressed.dropLast()))
        XCTAssertThrowsError(try AnnotationCompression.gunzip(compressed+Data([0])))
    }
}
