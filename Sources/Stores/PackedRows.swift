import Foundation

/// Lossless storage for rows older than the retention window. The original
/// bytes of every field are kept, so a packed row reads back exactly as saved.
enum PackedRows {
    static let size = 512
    static func encode(_ rows: [[Data]]) throws -> Data {
        var raw = Data()
        for field in rows.joined() {
            guard let length = UInt32(exactly: field.count) else { throw RequestArchive.failure("A saved row exceeds storage bounds") }
            withUnsafeBytes(of: length.littleEndian) { raw.append(contentsOf: $0) }
            raw.append(field)
        }
        let packed = try (raw as NSData).compressed(using: .lzfse) as Data
        // Prove the round trip before a caller removes the original rows.
        guard try decode(packed, fields: rows.first?.count ?? 0, count: rows.count) == rows else {
            throw RequestArchive.failure("Older usage rows could not be packed exactly; the originals are retained")
        }
        return packed
    }
    static func decode(_ packed: Data, fields: Int, count: Int) throws -> [[Data]] {
        let damaged = RequestArchive.failure("Older usage rows are unreadable; they have been preserved")
        guard fields > 0, count >= 0, let raw = try? (packed as NSData).decompressed(using: .lzfse) else { throw damaged }
        let bytes = UnsafeRawBufferPointer(start: raw.bytes, count: raw.length)
        return try withExtendedLifetime(raw) {
            var offset = 0
            var rows: [[Data]] = []; rows.reserveCapacity(count)
            for _ in 0..<count {
                var row: [Data] = []; row.reserveCapacity(fields)
                for _ in 0..<fields {
                    guard bytes.count - offset >= 4 else { throw damaged }
                    let length = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                    offset += 4
                    guard length <= bytes.count - offset else { throw damaged }
                    row.append(Data(bytes[offset..<offset + length])); offset += length
                }
                rows.append(row)
            }
            guard offset == bytes.count else { throw damaged }
            return rows
        }
    }
}
