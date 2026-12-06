import Foundation

/// Reads one key out of a LevelDB folder by parsing its files, without opening the database, so the
/// app that owns the folder is never locked out. Chromium keeps a page's localStorage in such a folder.
enum LevelDBReader {
    static let maximumFileSize = 32_000_000
    static let maximumBlockSize = 16_000_000

    /// The text a page stored under `key` in localStorage, or nil when it stored nothing there.
    static func localStorageText(key: String, origin: String, in folder: URL) -> String? {
        localStorageTexts(keys: [key], origin: origin, in: folder)[key]
    }

    /// The texts a page stored under `keys` in localStorage, read in one pass over the folder.
    static func localStorageTexts(keys: [String], origin: String, in folder: URL) -> [String: String] {
        // Chromium files a localStorage key as "_<origin>", a zero byte, then the key marked Latin-1.
        let stored = keys.map { Array("_\(origin)".utf8) + [0, 1] + Array($0.utf8) }
        var texts: [String: String] = [:]
        for (key, value) in zip(keys, values(for: stored, in: folder)) {
            guard let value, let encoding = value.first else { continue }
            let text = Data(value.dropFirst())
            switch encoding {
            case 0: texts[key] = String(data: text, encoding: .utf16LittleEndian)
            case 1: texts[key] = String(data: text, encoding: .isoLatin1)
            default: break
            }
        }
        return texts
    }

    /// The newest value stored under `key`, or nil when the key is missing or was deleted.
    static func value(for key: [UInt8], in folder: URL) -> [UInt8]? {
        values(for: [key], in: folder)[0]
    }

    /// The newest value stored under each of `keys`, in the same order; each file is read once.
    static func values(for keys: [[UInt8]], in folder: URL) -> [[UInt8]?] {
        var newest = [(sequence: UInt64, value: [UInt8]?)?](repeating: nil, count: keys.count)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return keys.map { _ in nil } }
        for name in names where name.hasSuffix(".log") || name.hasSuffix(".ldb") {
            let url = folder.appendingPathComponent(name)
            // Read a copy: the owner may shorten or delete the file at any moment.
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maximumFileSize,
                  let data = try? Data(contentsOf: url), data.count <= maximumFileSize else { continue }
            let bytes = [UInt8](data)
            for (place, key) in keys.enumerated() {
                let offer: (UInt64, [UInt8]?) -> Void = { sequence, value in
                    if newest[place].map({ sequence >= $0.sequence }) ?? true { newest[place] = (sequence, value) }
                }
                if name.hasSuffix(".log") {
                    scanLog(bytes, key: key, offer: offer)
                } else {
                    scanTable(bytes, key: key, offer: offer)
                }
            }
        }
        return newest.map { $0?.value }
    }

    // MARK: Write-ahead log

    /// The log is a run of 32 KB blocks. A write is one record, split into fragments where it crosses
    /// a block edge; each fragment has a 7-byte header: checksum, length, and its place in the record.
    static func scanLog(_ bytes: [UInt8], key: [UInt8], offer: (UInt64, [UInt8]?) -> Void) {
        let blockSize = 32_768
        var index = 0
        var record: [UInt8] = []
        var assembling = false
        while index + 7 <= bytes.count {
            let left = blockSize - index % blockSize
            if left < 7 {
                index += left
                continue
            }
            let length = Int(bytes[index + 4]) | Int(bytes[index + 5]) << 8
            let kind = bytes[index + 6]
            if kind == 0 && length == 0 {
                // Space set aside but not written yet.
                index += left
                continue
            }
            let start = index + 7
            guard length <= left - 7, start + length <= bytes.count else { return }
            let fragment = bytes[start..<start + length]
            index = start + length
            switch kind {
            case 1:
                scanBatch(Array(fragment), key: key, offer: offer)
                assembling = false
            case 2:
                record = Array(fragment)
                assembling = true
            case 3:
                if assembling { record += fragment }
            case 4:
                if assembling {
                    record += fragment
                    scanBatch(record, key: key, offer: offer)
                }
                assembling = false
            default:
                assembling = false
            }
        }
    }

    /// One write: a sequence number, a count, then that many puts and deletions.
    private static func scanBatch(_ record: [UInt8], key: [UInt8], offer: (UInt64, [UInt8]?) -> Void) {
        guard record.count >= 12 else { return }
        let sequence = littleEndian(record, at: 0, count: 8)
        let count = littleEndian(record, at: 8, count: 4)
        var reader = ByteReader(bytes: record, index: 12, end: record.count)
        var position: UInt64 = 0
        while position < count, let kind = reader.byte(), let name = reader.lengthPrefixed() {
            let matches = record[name].elementsEqual(key)
            if kind == 1 {
                guard let value = reader.lengthPrefixed() else { return }
                if matches { offer(sequence &+ position, Array(record[value])) }
            } else if kind == 0 {
                if matches { offer(sequence &+ position, nil) }
            } else {
                return
            }
            position += 1
        }
    }

    // MARK: Sorted tables

    /// A table ends in a footer that points at its index; the index names the last key of each data
    /// block. Only the blocks that can hold `key` are opened.
    static func scanTable(_ bytes: [UInt8], key: [UInt8], offer: (UInt64, [UInt8]?) -> Void) {
        guard bytes.count >= 48 else { return }
        var footer = ByteReader(bytes: bytes, index: bytes.count - 48, end: bytes.count - 8)
        guard footer.varint() != nil, footer.varint() != nil,
              let indexOffset = footer.varint(), let indexSize = footer.varint(),
              let index = block(in: bytes, offset: indexOffset, size: indexSize) else { return }
        var previous: [UInt8]?
        var handles: [(offset: Int, size: Int)] = []
        entries(in: index) { last, handle in
            // Keys in a table carry 8 more bytes: the write's sequence number and kind.
            guard last.count >= 8 else { return false }
            let lastName = Array(last.dropLast(8))
            if let previous, previous.lexicographicallyPrecedes(key) == false, previous != key { return false }
            if !lastName.lexicographicallyPrecedes(key) {
                var reader = ByteReader(bytes: handle, index: 0, end: handle.count)
                if let offset = reader.varint(), let size = reader.varint() { handles.append((offset, size)) }
            }
            previous = lastName
            return true
        }
        for handle in handles {
            guard let data = block(in: bytes, offset: handle.offset, size: handle.size) else { continue }
            entries(in: data) { stored, value in
                guard stored.count >= 8, stored.dropLast(8).elementsEqual(key) else { return true }
                let tag = littleEndian(stored, at: stored.count - 8, count: 8)
                offer(tag >> 8, tag & 0xff == 1 ? value : nil)
                return true
            }
        }
    }

    /// A block's bytes, unpacked if the table stored it compressed.
    private static func block(in bytes: [UInt8], offset: Int, size: Int) -> [UInt8]? {
        guard offset >= 0, size >= 0, size <= maximumBlockSize, offset <= bytes.count,
              size < bytes.count - offset else { return nil }
        let body = bytes[offset..<offset + size]
        switch bytes[offset + size] {
        case 0: return Array(body)
        case 1: return snappyDecompress(Array(body), limit: maximumBlockSize)
        default: return nil
        }
    }

    /// Walks a block's entries in order. A key is stored as the part it does not share with the key
    /// before it. Stops when `body` returns false.
    private static func entries(in block: [UInt8], _ body: (_ key: [UInt8], _ value: [UInt8]) -> Bool) {
        guard block.count >= 4 else { return }
        let restarts = Int(littleEndian(block, at: block.count - 4, count: 4))
        guard restarts <= (block.count - 4) / 4 else { return }
        var reader = ByteReader(bytes: block, index: 0, end: block.count - 4 - 4 * restarts)
        var key: [UInt8] = []
        while reader.index < reader.end {
            guard let shared = reader.varint(), let fresh = reader.varint(), let length = reader.varint(),
                  shared <= key.count, let rest = reader.take(fresh), let value = reader.take(length) else { return }
            key = Array(key[..<shared]) + block[rest]
            if !body(key, Array(block[value])) { return }
        }
    }

    // MARK: Snappy

    /// Unpacks Snappy's raw format: a length, then runs of literal bytes and copies of earlier output.
    static func snappyDecompress(_ input: [UInt8], limit: Int) -> [UInt8]? {
        var reader = ByteReader(bytes: input, index: 0, end: input.count)
        guard let expected = reader.varint(), expected <= limit else { return nil }
        var output: [UInt8] = []
        output.reserveCapacity(expected)
        while let tag = reader.byte() {
            var length: Int
            var distance = 0
            switch tag & 3 {
            case 0:
                length = Int(tag >> 2)
                if length >= 60 {
                    guard let wide = reader.take(length - 59) else { return nil }
                    length = Int(littleEndian(input, at: wide.lowerBound, count: wide.count))
                }
                length += 1
                guard let literal = reader.take(length), output.count + length <= expected else { return nil }
                output += input[literal]
                continue
            case 1:
                guard let low = reader.byte() else { return nil }
                length = Int((tag >> 2) & 7) + 4
                distance = Int(tag >> 5) << 8 | Int(low)
            case 2:
                guard let wide = reader.take(2) else { return nil }
                length = Int(tag >> 2) + 1
                distance = Int(littleEndian(input, at: wide.lowerBound, count: 2))
            default:
                guard let wide = reader.take(4) else { return nil }
                length = Int(tag >> 2) + 1
                distance = Int(littleEndian(input, at: wide.lowerBound, count: 4))
            }
            guard distance > 0, distance <= output.count, output.count + length <= expected else { return nil }
            // A copy may run into the bytes it is writing, so it goes one byte at a time.
            let start = output.count - distance
            for offset in 0..<length { output.append(output[start + offset]) }
        }
        return output.count == expected ? output : nil
    }

    private static func littleEndian(_ bytes: [UInt8], at index: Int, count: Int) -> UInt64 {
        var value: UInt64 = 0
        for offset in 0..<count { value |= UInt64(bytes[index + offset]) << (8 * UInt64(offset)) }
        return value
    }
}

/// Steps through bytes without ever reading past `end`.
private struct ByteReader {
    let bytes: [UInt8]
    var index: Int
    let end: Int

    mutating func byte() -> UInt8? {
        guard index < end else { return nil }
        defer { index += 1 }
        return bytes[index]
    }

    /// A number stored seven bits to a byte, lowest first.
    mutating func varint() -> Int? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while shift < 63, let next = byte() {
            value |= UInt64(next & 0x7f) << shift
            if next < 0x80 { return value <= UInt64(Int32.max) ? Int(value) : nil }
            shift += 7
        }
        return nil
    }

    mutating func take(_ count: Int) -> Range<Int>? {
        guard count >= 0, count <= end - index else { return nil }
        defer { index += count }
        return index..<index + count
    }

    mutating func lengthPrefixed() -> Range<Int>? {
        guard let count = varint() else { return nil }
        return take(count)
    }
}
