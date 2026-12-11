import Foundation
import CZlib

/// Lossless, bounded gzip for annotation transport. IDs and decoded JSON remain unchanged.
public enum AnnotationCompression {
    public enum Failure: Error { case invalidData, sizeLimit }

    public static func gzip(_ data: Data) throws -> Data {
        guard data.count <= 16_000_000 else { throw Failure.sizeLimit }
        var stream = z_stream()
        guard deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, MAX_WBITS + 16, 8,
                            Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw Failure.invalidData }
        defer { deflateEnd(&stream) }
        let capacity = Int(deflateBound(&stream, uLong(data.count)))
        let count = data.count
        var output = Data(count: capacity)
        let status = data.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { target in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(count)
                stream.next_out = target.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(capacity)
                return deflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END else { throw Failure.invalidData }
        output.count = Int(stream.total_out)
        return output
    }

    public static func gunzip(_ data: Data, limit: Int = 16_000_000) throws -> Data {
        guard limit >= 0, limit <= 16_000_000, data.count <= 16_000_000 else { throw Failure.sizeLimit }
        var stream = z_stream()
        guard inflateInit2_(&stream, MAX_WBITS + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw Failure.invalidData }
        defer { inflateEnd(&stream) }
        let count = data.count, capacity = limit + 1
        var output = Data(count: capacity)
        let status = data.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { target in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(count)
                stream.next_out = target.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(capacity)
                return inflate(&stream, Z_FINISH)
            }
        }
        guard stream.total_out <= limit else { throw Failure.sizeLimit }
        guard status == Z_STREAM_END, stream.avail_in == 0 else { throw Failure.invalidData }
        output.count = Int(stream.total_out)
        return output
    }
}
