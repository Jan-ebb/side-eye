import Foundation

/// Reads the newest turn of a cloud chat from the store Cursor 3 keeps for its agents window, in
/// `Cursor/molten/cloud-blobs`. Cursor 3 stopped updating the transcript index that Cursor 2 kept, so
/// this store is the only place on the Mac that says what was last asked and answered.
///
/// A chat has a list of its turns in `turns/<chat>`. Every turn, message and step is a small file named
/// by its hash and filed under the hash's first two characters. Cursor writes a turn when it ends.
enum CursorAgentStore {
    struct Turn: Equatable {
        /// The newest message you sent.
        var request: String?
        /// What the agent told you since then, oldest first.
        var messages: [String]
        /// When the newest turn began and ended, in milliseconds since 1970.
        var startedAt: Double
        var endedAt: Double
    }

    static let maximumFileSize = 2_000_000
    /// How far back to look for the newest message you sent, and how many steps to open on the way.
    static let maximumTurns = 6
    static let maximumSteps = 80
    static let maximumText = 2_500

    static func latestTurn(of chat: String, home: URL) -> Turn? {
        let root = home.appendingPathComponent("Library/Application Support/Cursor/molten/cloud-blobs", isDirectory: true)
        // One folder per account. The chat's newest list wins if two accounts hold it.
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        let lists = folders.compactMap { folder -> (folder: URL, list: TurnList)? in
            guard let bytes = file(folder.appendingPathComponent("turns").appendingPathComponent(chat)),
                  let list = turnList(bytes) else { return nil }
            return (folder, list)
        }
        guard let newest = lists.max(by: { $0.list.endedAt < $1.list.endedAt }) else { return nil }
        return turn(newest.list, in: newest.folder)
    }

    // MARK: The list of turns

    struct TurnList {
        var hashes: [[UInt8]]
        var startedAt: Double
        var endedAt: Double
    }

    /// The list is a time, a count, one 32-byte hash per turn, then two numbers per turn: how long
    /// the turn took and when it ended.
    static func turnList(_ bytes: [UInt8]) -> TurnList? {
        guard bytes.count >= 12 else { return nil }
        let count = Int(littleEndian(bytes, at: 8, count: 4))
        guard count > 0, count <= 200_000, bytes.count >= 12 + 48 * count else { return nil }
        let hashes = (0..<count).map { Array(bytes[(12 + 32 * $0)..<(44 + 32 * $0)]) }
        let times = 12 + 32 * count + 16 * (count - 1)
        let took = Double(bitPattern: littleEndian(bytes, at: times, count: 8))
        let ended = Double(bitPattern: littleEndian(bytes, at: times + 8, count: 8))
        guard took.isFinite, ended.isFinite, took >= 0, ended > 0 else { return nil }
        return TurnList(hashes: hashes, startedAt: ended - took, endedAt: ended)
    }

    private static func turn(_ list: TurnList, in folder: URL) -> Turn {
        var result = Turn(request: nil, messages: [], startedAt: list.startedAt, endedAt: list.endedAt)
        var opened = 0
        var length = 0
        for hash in list.hashes.suffix(maximumTurns).reversed() {
            // A turn names the message that started it and every step the agent took.
            guard let turn = blob(hash, in: folder), let body = fields(turn).first(where: { $0.number == 1 })?.bytes else { break }
            let parts = fields(body)
            var said: [String] = []
            for step in parts.filter({ $0.number == 2 }).reversed() where opened < maximumSteps && length < maximumText {
                opened += 1
                guard let text = blob(step.bytes, in: folder).flatMap(message) else { continue }
                said.insert(text, at: 0)
                length += text.count
            }
            result.messages.insert(contentsOf: said, at: 0)
            // A turn Cursor started on its own, such as a reminder, has no message of yours: the one
            // before it does. A message that is named but missing ends the search, so that an older
            // request is never paired with a newer answer.
            guard let named = parts.first(where: { $0.number == 1 }) else { continue }
            guard let user = blob(named.bytes, in: folder) else { break }
            let message = fields(user)
            let simulated = message.contains { $0.number == 5 && $0.value == 1 }
            if !simulated, let text = message.first(where: { $0.number == 1 }).flatMap({ string($0.bytes) }) {
                result.request = text
                break
            }
        }
        return result
    }

    /// What a step says to you: the agent's own words, or a message it sent you with its message tool,
    /// which is how a cloud agent answers. Thinking and every other tool say nothing to you.
    static func message(_ step: [UInt8]) -> String? {
        guard let kind = fields(step).first else { return nil }
        switch kind.number {
        case 1:
            return fields(kind.bytes).first { $0.number == 1 }.flatMap { string($0.bytes) }
        case 2:
            // Tool 55 is "send message": its arguments hold the text and any questions it puts to you.
            guard let call = fields(kind.bytes).first(where: { $0.number == 55 }),
                  let arguments = fields(call.bytes).first(where: { $0.number == 1 }) else { return nil }
            var lines: [String] = []
            for part in fields(arguments.bytes) {
                if part.number == 1, let text = fields(part.bytes).first(where: { $0.number == 1 }).flatMap({ string($0.bytes) }) {
                    lines.append(text)
                } else if part.number == 6, let prompt = fields(part.bytes).first(where: { $0.number == 2 }).flatMap({ string($0.bytes) }) {
                    lines.append(prompt)
                }
            }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        default:
            return nil
        }
    }

    // MARK: Files

    private static func blob(_ hash: [UInt8], in folder: URL) -> [UInt8]? {
        guard hash.count == 32 else { return nil }
        let name = hash.map { String(format: "%02x", $0) }.joined()
        return file(folder.appendingPathComponent(String(name.prefix(2))).appendingPathComponent(name))
    }

    private static func file(_ url: URL) -> [UInt8]? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maximumFileSize,
              let data = try? Data(contentsOf: url), data.count <= maximumFileSize else { return nil }
        return [UInt8](data)
    }

    private static func string(_ bytes: [UInt8]) -> String? {
        guard let text = String(bytes: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    // MARK: Protocol buffers

    /// One field of a message: its number, and its bytes if it holds text or another message, or its
    /// value if it is a number.
    struct Field {
        var number: Int
        var bytes: [UInt8] = []
        var value: UInt64 = 0
    }

    /// The fields of a message, up to the first byte that does not belong to one.
    static func fields(_ bytes: [UInt8]) -> [Field] {
        var result: [Field] = []
        var index = 0
        func varint() -> UInt64? {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while index < bytes.count, shift < 64 {
                let byte = bytes[index]
                index += 1
                value |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { return value }
                shift += 7
            }
            return nil
        }
        while index < bytes.count {
            guard let key = varint(), key >> 3 > 0, key >> 3 < 1 << 29 else { break }
            let number = Int(key >> 3)
            switch key & 7 {
            case 0:
                guard let value = varint() else { return result }
                result.append(Field(number: number, value: value))
            case 1:
                guard bytes.count - index >= 8 else { return result }
                index += 8
            case 2:
                guard let length = varint(), length <= UInt64(bytes.count - index) else { return result }
                result.append(Field(number: number, bytes: Array(bytes[index..<index + Int(length)])))
                index += Int(length)
            case 5:
                guard bytes.count - index >= 4 else { return result }
                index += 4
            default:
                return result
            }
        }
        return result
    }

    private static func littleEndian(_ bytes: [UInt8], at index: Int, count: Int) -> UInt64 {
        var value: UInt64 = 0
        for offset in 0..<count { value |= UInt64(bytes[index + offset]) << (8 * UInt64(offset)) }
        return value
    }
}
