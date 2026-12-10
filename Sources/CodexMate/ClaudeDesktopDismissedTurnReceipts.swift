import Foundation

/// The next-step cards (`mcp__ccd_turn__wrap_up`) the user closed with X in Claude Desktop,
/// keyed by Desktop session id (`local_…`) and holding the closed cards' tool_use ids.
struct ClaudeDesktopDismissedTurnReceipts: Equatable, Sendable {
    let toolUseIDsBySessionID: [String: Set<String>]

    func contains(sessionID: String, toolUseID: String) -> Bool {
        toolUseIDsBySessionID[sessionID]?.contains(toolUseID) == true
    }

    static func parse(_ json: String) -> ClaudeDesktopDismissedTurnReceipts? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
            return nil
        }

        var receipts: [String: Set<String>] = [:]
        for (sessionID, value) in object {
            guard let toolUseIDs = value as? [Any] else {
                continue
            }
            receipts[sessionID] = Set(toolUseIDs.compactMap { $0 as? String })
        }
        return ClaudeDesktopDismissedTurnReceipts(toolUseIDsBySessionID: receipts)
    }
}

/// Reads `epitaxy.dismissedTurnReceipts` from Claude Desktop's renderer Local Storage.
/// Private app data, last checked against Claude Desktop 18.57950.2; nil means the store could not be read.
struct ClaudeDesktopDismissedTurnReceiptsStore {
    static let storageKey = Data("_https://claude.ai".utf8) + Data([0x00, 0x01]) + Data("epitaxy.dismissedTurnReceipts".utf8)

    static func defaultDirectoryURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/Local Storage/leveldb", isDirectory: true)
    }

    private struct FileSignature: Equatable {
        let name: String
        let size: Int
        let modifiedAt: Date
    }

    private let directoryURL: URL
    private var cachedSignatures: [FileSignature]?
    private var cachedReceipts: ClaudeDesktopDismissedTurnReceipts?

    init(directoryURL: URL = Self.defaultDirectoryURL()) {
        self.directoryURL = directoryURL
    }

    mutating func receipts() -> ClaudeDesktopDismissedTurnReceipts? {
        let fileManager = FileManager.default
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else {
            cachedSignatures = nil
            cachedReceipts = nil
            return nil
        }

        let files = entries
            .filter { ["log", "ldb"].contains($0.pathExtension) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let signatures = files.compactMap { url -> FileSignature? in
            guard let values = try? url.resourceValues(forKeys: keys),
                  let modifiedAt = values.contentModificationDate else {
                return nil
            }
            return FileSignature(name: url.lastPathComponent, size: values.fileSize ?? 0, modifiedAt: modifiedAt)
        }
        if signatures == cachedSignatures {
            return cachedReceipts
        }

        var latest: LevelDBReader.Entry?
        var readAnyFile = false
        for url in files {
            guard let data = try? Data(contentsOf: url) else {
                continue
            }
            let isLog = url.pathExtension == "log"
            readAnyFile = readAnyFile || (isLog ? LevelDBReader.isReadableLog(data) : LevelDBReader.isReadableTable(data))
            let entry = isLog
                ? LevelDBReader.latestLogEntry(in: data, userKey: Self.storageKey)
                : LevelDBReader.latestTableEntry(in: data, userKey: Self.storageKey)
            if let entry, entry.sequence >= (latest?.sequence ?? 0) {
                latest = entry
            }
        }

        let receipts: ClaudeDesktopDismissedTurnReceipts?
        if !readAnyFile {
            receipts = nil
        } else if let value = latest?.value {
            // A value that is there but cannot be decoded leaves the closed cards unknown.
            receipts = Self.localStorageString(from: value).flatMap(ClaudeDesktopDismissedTurnReceipts.parse(_:))
        } else {
            // The store is readable and the user has not closed any card (or Desktop cleared them).
            receipts = ClaudeDesktopDismissedTurnReceipts(toolUseIDsBySessionID: [:])
        }
        cachedSignatures = signatures
        cachedReceipts = receipts
        return receipts
    }

    /// Chromium prefixes Local Storage values with 0 for UTF-16LE or 1 for Latin-1.
    static func localStorageString(from value: Data) -> String? {
        guard let marker = value.first else {
            return nil
        }

        let body = value.dropFirst()
        switch marker {
        case 0:
            return String(data: body, encoding: .utf16LittleEndian)
        case 1:
            return String(data: body, encoding: .isoLatin1)
        default:
            return nil
        }
    }
}

/// Just enough of the LevelDB file formats to look up one key: write-ahead logs, sorted tables,
/// and Snappy block compression. Damaged or half-written data is skipped, never trusted.
enum LevelDBReader {
    struct Entry: Equatable {
        let sequence: UInt64
        /// nil when the newest record deletes the key.
        let value: Data?
    }

    // MARK: Write-ahead log

    static func isReadableLog(_ data: Data) -> Bool {
        !logRecords(in: data).isEmpty
    }

    static func isReadableTable(_ data: Data) -> Bool {
        data.count >= 48 && readUInt64LE(data, at: data.endIndex - 8) == 0xdb4775248b80fb57
    }

    static func latestLogEntry(in data: Data, userKey: Data) -> Entry? {
        var latest: Entry?
        for batch in logRecords(in: data) {
            guard batch.count >= 12 else {
                continue
            }

            var sequence = readUInt64LE(batch, at: batch.startIndex)
            var reader = ByteReader(data: batch, offset: batch.startIndex + 12)
            while !reader.isAtEnd {
                guard let tag = reader.readByte(),
                      let key = reader.readLengthPrefixed() else {
                    break
                }

                var value: Data?
                if tag == 1 {
                    guard let putValue = reader.readLengthPrefixed() else {
                        break
                    }
                    value = putValue
                } else if tag != 0 {
                    break
                }

                if key == userKey, sequence >= (latest?.sequence ?? 0) {
                    latest = Entry(sequence: sequence, value: value)
                }
                sequence &+= 1
            }
        }
        return latest
    }

    /// Reassembles the log's 32 KiB-block records into write batches.
    static func logRecords(in data: Data) -> [Data] {
        let blockSize = 32 * 1024
        var records: [Data] = []
        var pending: Data?
        var offset = data.startIndex

        while offset + 7 <= data.endIndex {
            let blockRemaining = blockSize - ((offset - data.startIndex) % blockSize)
            if blockRemaining < 7 {
                offset += blockRemaining
                continue
            }

            let length = Int(data[offset + 4]) | (Int(data[offset + 5]) << 8)
            let type = data[offset + 6]
            let start = offset + 7
            guard type != 0, length <= blockRemaining - 7, start + length <= data.endIndex else {
                // Zero padding or a torn write; move to the next block.
                offset += blockRemaining
                pending = nil
                continue
            }

            let payload = data[start..<(start + length)]
            switch type {
            case 1:
                records.append(Data(payload))
                pending = nil
            case 2:
                pending = Data(payload)
            case 3:
                pending?.append(payload)
            case 4:
                if var fragment = pending {
                    fragment.append(payload)
                    records.append(fragment)
                }
                pending = nil
            default:
                pending = nil
            }
            offset = start + length
        }
        return records
    }

    // MARK: Sorted table

    static func latestTableEntry(in data: Data, userKey: Data) -> Entry? {
        let footerLength = 48
        guard data.count >= footerLength,
              readUInt64LE(data, at: data.endIndex - 8) == 0xdb4775248b80fb57 else {
            return nil
        }

        var footer = ByteReader(data: data, offset: data.endIndex - footerLength)
        guard footer.readBlockHandle() != nil,
              let indexHandle = footer.readBlockHandle(),
              let indexBlock = block(in: data, handle: indexHandle) else {
            return nil
        }

        var latest: Entry?
        for (separator, handleBytes) in blockEntries(indexBlock) {
            // Index keys are upper bounds for their data block; skip blocks that end before the key.
            guard separator.count >= 8, compareBytes(separator.dropLast(8), userKey) >= 0 else {
                continue
            }

            var handleReader = ByteReader(data: handleBytes, offset: handleBytes.startIndex)
            if let handle = handleReader.readBlockHandle(),
               let dataBlock = block(in: data, handle: handle) {
                for (internalKey, value) in blockEntries(dataBlock) where internalKey.count >= 8 {
                    guard internalKey.dropLast(8).elementsEqual(userKey) else {
                        continue
                    }

                    let trailer = readUInt64LE(internalKey, at: internalKey.endIndex - 8)
                    let sequence = trailer >> 8
                    if sequence >= (latest?.sequence ?? 0) {
                        latest = Entry(sequence: sequence, value: trailer & 0xff == 1 ? value : nil)
                    }
                }
            }

            // Later blocks hold only larger keys once this block's bound passes the key.
            if compareBytes(separator.dropLast(8), userKey) > 0 {
                break
            }
        }
        return latest
    }

    struct BlockHandle: Equatable {
        let offset: Int
        let size: Int
    }

    static func block(in data: Data, handle: BlockHandle) -> Data? {
        let start = data.startIndex + handle.offset
        guard handle.offset >= 0, handle.size >= 0, start + handle.size + 5 <= data.endIndex else {
            return nil
        }

        let contents = data[start..<(start + handle.size)]
        switch data[start + handle.size] {
        case 0:
            return Data(contents)
        case 1:
            return snappyDecompress(Data(contents))
        default:
            return nil
        }
    }

    static func blockEntries(_ block: Data) -> [(key: Data, value: Data)] {
        guard block.count >= 4 else {
            return []
        }

        let restartCount = Int(readUInt32LE(block, at: block.endIndex - 4))
        let restartsStart = block.endIndex - 4 - restartCount * 4
        guard restartCount >= 0, restartsStart >= block.startIndex else {
            return []
        }

        var entries: [(key: Data, value: Data)] = []
        var reader = ByteReader(data: block, offset: block.startIndex, end: restartsStart)
        var previousKey = Data()
        while !reader.isAtEnd {
            guard let shared = reader.readVarint(),
                  let unshared = reader.readVarint(),
                  let valueLength = reader.readVarint(),
                  shared <= UInt64(previousKey.count),
                  let suffix = reader.readBytes(Int(unshared)),
                  let value = reader.readBytes(Int(valueLength)) else {
                break
            }

            let key = previousKey.prefix(Int(shared)) + suffix
            entries.append((Data(key), value))
            previousKey = Data(key)
        }
        return entries
    }

    // MARK: Snappy

    static func snappyDecompress(_ input: Data) -> Data? {
        var reader = ByteReader(data: input, offset: input.startIndex)
        guard let expectedLength = reader.readVarint(), expectedLength < 64 * 1024 * 1024 else {
            return nil
        }

        var output = [UInt8]()
        output.reserveCapacity(Int(expectedLength))
        while !reader.isAtEnd {
            guard let tag = reader.readByte() else {
                return nil
            }

            switch tag & 0x03 {
            case 0:
                var length = Int(tag >> 2) + 1
                if length > 60 {
                    let extraBytes = length - 60
                    guard let bytes = reader.readBytes(extraBytes) else {
                        return nil
                    }
                    length = bytes.reversed().reduce(0) { ($0 << 8) | Int($1) } + 1
                }
                guard let literal = reader.readBytes(length) else {
                    return nil
                }
                output.append(contentsOf: literal)
                continue
            case 1:
                guard let next = reader.readByte() else {
                    return nil
                }
                let length = Int((tag >> 2) & 0x07) + 4
                let distance = (Int(tag >> 5) << 8) | Int(next)
                guard copy(distance: distance, length: length, into: &output) else {
                    return nil
                }
            case 2:
                guard let bytes = reader.readBytes(2) else {
                    return nil
                }
                let distance = Int(bytes[bytes.startIndex]) | (Int(bytes[bytes.startIndex + 1]) << 8)
                guard copy(distance: distance, length: Int(tag >> 2) + 1, into: &output) else {
                    return nil
                }
            default:
                guard let bytes = reader.readBytes(4) else {
                    return nil
                }
                let distance = bytes.reversed().reduce(0) { ($0 << 8) | Int($1) }
                guard copy(distance: distance, length: Int(tag >> 2) + 1, into: &output) else {
                    return nil
                }
            }
        }

        return output.count == Int(expectedLength) ? Data(output) : nil
    }

    private static func copy(distance: Int, length: Int, into output: inout [UInt8]) -> Bool {
        guard distance > 0, distance <= output.count else {
            return false
        }

        let start = output.count - distance
        for index in 0..<length {
            output.append(output[start + index])
        }
        return true
    }

    // MARK: Bytes

    static func compareBytes<A: Collection, B: Collection>(_ lhs: A, _ rhs: B) -> Int
    where A.Element == UInt8, B.Element == UInt8 {
        for (left, right) in zip(lhs, rhs) where left != right {
            return left < right ? -1 : 1
        }
        return lhs.count == rhs.count ? 0 : (lhs.count < rhs.count ? -1 : 1)
    }

    static func readUInt32LE(_ data: Data, at index: Data.Index) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | (UInt32(data[index + $1]) << (8 * UInt32($1))) }
    }

    static func readUInt64LE(_ data: Data, at index: Data.Index) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { $0 | (UInt64(data[index + $1]) << (8 * UInt64($1))) }
    }

    struct ByteReader {
        let data: Data
        var offset: Data.Index
        let end: Data.Index

        init(data: Data, offset: Data.Index, end: Data.Index? = nil) {
            self.data = data
            self.offset = offset
            self.end = end ?? data.endIndex
        }

        var isAtEnd: Bool {
            offset >= end
        }

        mutating func readByte() -> UInt8? {
            guard offset < end else {
                return nil
            }
            defer { offset += 1 }
            return data[offset]
        }

        mutating func readBytes(_ count: Int) -> Data? {
            guard count >= 0, offset + count <= end else {
                return nil
            }
            defer { offset += count }
            return Data(data[offset..<(offset + count)])
        }

        mutating func readVarint() -> UInt64? {
            var result: UInt64 = 0
            for shift in stride(from: 0, to: 64, by: 7) {
                guard let byte = readByte() else {
                    return nil
                }
                result |= UInt64(byte & 0x7f) << UInt64(shift)
                if byte & 0x80 == 0 {
                    return result
                }
            }
            return nil
        }

        mutating func readLengthPrefixed() -> Data? {
            guard let length = readVarint(), length <= UInt64(Int.max) else {
                return nil
            }
            return readBytes(Int(length))
        }

        mutating func readBlockHandle() -> BlockHandle? {
            guard let offset = readVarint(), let size = readVarint(),
                  offset <= UInt64(Int.max), size <= UInt64(Int.max) else {
                return nil
            }
            return BlockHandle(offset: Int(offset), size: Int(size))
        }
    }
}
