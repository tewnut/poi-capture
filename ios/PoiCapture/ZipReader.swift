import Compression
import Foundation

/**
 * Reads entries of a ZIP file in place (stored or deflated; no ZIP64), e.g. an offline road pack: thousands of small
 * cell files read one at a time while riding, so the pack is never unzipped (as the Android app's java.util.zip). The
 * file is memory-mapped; deflate is undone with Apple's Compression (raw DEFLATE = COMPRESSION_ZLIB).
 */
final class ZipReader {
    private struct Entry { let method: UInt16; let compressed: Int; let size: Int; let localOffset: Int }

    private let data: Data
    private let entries: [String: Entry]
    private let lock = NSLock()

    init(url: URL) throws {
        data = try Data(contentsOf: url, options: .alwaysMapped)
        entries = try ZipReader.directory(data)
    }

    var names: [String] { Array(entries.keys) }
    func contains(_ name: String) -> Bool { entries[name] != nil }

    /** An entry's bytes, nil when the ZIP has no such entry (or it cannot be read). */
    func read(_ name: String) -> Data? {
        guard let e = entries[name] else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let h = e.localOffset
        guard h + 30 <= data.count, u32(data, h) == 0x04034b50 else { return nil }
        let start = h + 30 + Int(u16(data, h + 26)) + Int(u16(data, h + 28))
        guard start + e.compressed <= data.count else { return nil }
        let raw = data.subdata(in: start..<(start + e.compressed))
        switch e.method {
        case 0: return raw
        case 8: return ZipReader.inflate(raw, size: e.size)
        default: return nil
        }
    }

    func text(_ name: String) -> String? { read(name).flatMap { String(data: $0, encoding: .utf8) } }

    // ---------------------------------------------------------------- format

    private static func directory(_ d: Data) throws -> [String: Entry] {
        // the end-of-central-directory record: in the last 64 KiB + 22 bytes
        let minEnd = max(0, d.count - 65_557)
        var eocd = -1
        var i = d.count - 22
        while i >= minEnd { if u32(d, i) == 0x06054b50 { eocd = i; break }; i -= 1 }
        guard eocd >= 0 else { throw CocoaError(.fileReadCorruptFile) }
        let count = Int(u16(d, eocd + 10))
        var p = Int(u32(d, eocd + 16))
        var out: [String: Entry] = [:]
        out.reserveCapacity(count)
        for _ in 0..<count {
            guard p + 46 <= d.count, u32(d, p) == 0x02014b50 else { throw CocoaError(.fileReadCorruptFile) }
            let method = u16(d, p + 10)
            let compressed = Int(u32(d, p + 20)), size = Int(u32(d, p + 24))
            let n = Int(u16(d, p + 28)), extra = Int(u16(d, p + 30)), comment = Int(u16(d, p + 32))
            let local = Int(u32(d, p + 42))
            guard p + 46 + n <= d.count else { throw CocoaError(.fileReadCorruptFile) }
            let name = String(decoding: d.subdata(in: (p + 46)..<(p + 46 + n)), as: UTF8.self)
            out[name] = Entry(method: method, compressed: compressed, size: size, localOffset: local)
            p += 46 + n + extra + comment
        }
        return out
    }

    private static func inflate(_ src: Data, size: Int) -> Data? {
        if size == 0 { return Data() }
        var dst = Data(count: size)
        let written = dst.withUnsafeMutableBytes { (d: UnsafeMutableRawBufferPointer) -> Int in
            src.withUnsafeBytes { (s: UnsafeRawBufferPointer) -> Int in
                guard let dp = d.bindMemory(to: UInt8.self).baseAddress, let sp = s.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dp, size, sp, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        return written == size ? dst : nil
    }

    private static func u16(_ d: Data, _ o: Int) -> UInt16 { UInt16(d[d.startIndex + o]) | UInt16(d[d.startIndex + o + 1]) << 8 }
    private static func u32(_ d: Data, _ o: Int) -> UInt32 {
        UInt32(d[d.startIndex + o]) | UInt32(d[d.startIndex + o + 1]) << 8 | UInt32(d[d.startIndex + o + 2]) << 16 | UInt32(d[d.startIndex + o + 3]) << 24
    }
    private func u16(_ d: Data, _ o: Int) -> UInt16 { ZipReader.u16(d, o) }
    private func u32(_ d: Data, _ o: Int) -> UInt32 { ZipReader.u32(d, o) }
}
