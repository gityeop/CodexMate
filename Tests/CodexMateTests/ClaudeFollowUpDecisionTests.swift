import Foundation
import XCTest
@testable import CodexMate

/// Builds the LevelDB bytes Chromium writes for Local Storage, so the reader is tested on real formats.
private enum LevelDBFixture {
    static func varint(_ value: Int) -> Data {
        var value = UInt64(value)
        var bytes = Data()
        while value >= 0x80 {
            bytes.append(UInt8(value & 0x7f) | 0x80)
            value >>= 7
        }
        bytes.append(UInt8(value))
        return bytes
    }

    static func uint32(_ value: UInt32) -> Data {
        Data((0..<4).map { UInt8((value >> (8 * UInt32($0))) & 0xff) })
    }

    static func uint64(_ value: UInt64) -> Data {
        Data((0..<8).map { UInt8((value >> (8 * UInt64($0))) & 0xff) })
    }

    static func latin1Value(_ string: String) -> Data {
        Data([1]) + Data(string.utf8)
    }

    /// One write batch per put (nil value = delete), wrapped in FULL log records.
    static func log(_ writes: [(sequence: UInt64, key: Data, value: Data?)]) -> Data {
        var data = Data()
        for write in writes {
            var batch = uint64(write.sequence) + uint32(1)
            if let value = write.value {
                batch += Data([1]) + varint(write.key.count) + write.key + varint(value.count) + value
            } else {
                batch += Data([0]) + varint(write.key.count) + write.key
            }
            data += Data([0, 0, 0, 0]) + Data([UInt8(batch.count & 0xff), UInt8(batch.count >> 8), 1]) + batch
        }
        return data
    }

    static func block(_ entries: [(key: Data, value: Data)]) -> Data {
        var data = Data()
        for entry in entries {
            data += varint(0) + varint(entry.key.count) + varint(entry.value.count) + entry.key + entry.value
        }
        return data + uint32(0) + uint32(1)
    }

    static func internalKey(_ userKey: Data, sequence: UInt64, isPut: Bool = true) -> Data {
        userKey + uint64((sequence << 8) | (isPut ? 1 : 0))
    }

    /// A table with one data block per entry list, stored raw or Snappy-compressed as literals.
    static func table(_ dataBlocks: [[(key: Data, value: Data)]], snappy: Bool = false) -> Data {
        var file = Data()
        var indexEntries: [(key: Data, value: Data)] = []
        for entries in dataBlocks {
            let raw = block(entries)
            let stored = snappy ? snappyLiteral(raw) : raw
            let handle = varint(file.count) + varint(stored.count)
            file += stored + Data([snappy ? 1 : 0]) + uint32(0)
            indexEntries.append((entries.last!.key, handle))
        }

        let metaindex = block([])
        let metaindexHandle = varint(file.count) + varint(metaindex.count)
        file += metaindex + Data([0]) + uint32(0)
        let index = block(indexEntries)
        let indexHandle = varint(file.count) + varint(index.count)
        file += index + Data([0]) + uint32(0)

        var footer = metaindexHandle + indexHandle
        footer += Data(repeating: 0, count: 40 - footer.count)
        return file + footer + uint64(0xdb4775248b80fb57)
    }

    static func snappyLiteral(_ data: Data) -> Data {
        precondition(data.count <= 256)
        return varint(data.count) + Data([UInt8(60 << 2), UInt8(data.count - 1)]) + data
    }
}

final class ClaudeDesktopDismissedTurnReceiptsTests: XCTestCase {
    private var rootURL: URL!
    private let key = ClaudeDesktopDismissedTurnReceiptsStore.storageKey

    override func setUpWithError() throws {
        try super.setUpWithError()
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DismissedTurnReceiptsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let rootURL {
            try? FileManager.default.removeItem(at: rootURL)
        }
        try super.tearDownWithError()
    }

    private func write(_ data: Data, to name: String) throws {
        try data.write(to: rootURL.appendingPathComponent(name))
    }

    func testReadsReceiptsFromTheLogAndKeepsTheNewestWrite() throws {
        let older = LevelDBFixture.latin1Value(#"{"local_a":["toolu_old"]}"#)
        let newer = LevelDBFixture.latin1Value(#"{"local_a":["toolu_1","toolu_2"],"local_b":[]}"#)
        let otherKey = Data("_https://claude.ai".utf8) + Data([0, 1]) + Data("epitaxy.other".utf8)
        try write(
            LevelDBFixture.log([
                (sequence: 5, key: key, value: older),
                (sequence: 9, key: otherKey, value: LevelDBFixture.latin1Value("{}")),
                (sequence: 7, key: key, value: newer),
            ]),
            to: "000010.log"
        )

        var store = ClaudeDesktopDismissedTurnReceiptsStore(directoryURL: rootURL)
        let receipts = try XCTUnwrap(store.receipts())

        XCTAssertTrue(receipts.contains(sessionID: "local_a", toolUseID: "toolu_2"))
        XCTAssertFalse(receipts.contains(sessionID: "local_a", toolUseID: "toolu_old"))
        XCTAssertFalse(receipts.contains(sessionID: "local_b", toolUseID: "toolu_1"))
    }

    func testReadsSnappyCompressedTableAndLetsTheLogOverrideIt() throws {
        let tableValue = LevelDBFixture.latin1Value(#"{"local_a":["toolu_table"]}"#)
        let aKey = Data("_https://claude.ai".utf8) + Data([0, 1]) + Data("aaa".utf8)
        let zKey = Data("_https://claude.ai".utf8) + Data([0, 1]) + Data("zzz".utf8)
        try write(
            LevelDBFixture.table(
                [
                    [(LevelDBFixture.internalKey(aKey, sequence: 1), Data([1, 0x41]))],
                    [(LevelDBFixture.internalKey(key, sequence: 3), tableValue)],
                    [(LevelDBFixture.internalKey(zKey, sequence: 2), Data([1, 0x5a]))],
                ],
                snappy: true
            ),
            to: "000005.ldb"
        )

        var store = ClaudeDesktopDismissedTurnReceiptsStore(directoryURL: rootURL)
        XCTAssertEqual(
            store.receipts(),
            ClaudeDesktopDismissedTurnReceipts(toolUseIDsBySessionID: ["local_a": ["toolu_table"]])
        )

        try write(LevelDBFixture.log([(sequence: 4, key: key, value: nil)]), to: "000011.log")
        XCTAssertEqual(
            store.receipts(),
            ClaudeDesktopDismissedTurnReceipts(toolUseIDsBySessionID: [:]),
            "A newer delete in the log wins over the table and leaves no closed cards"
        )
    }

    func testReadableStoreWithoutTheKeyMeansNoClosedCards() throws {
        let otherKey = Data("_https://claude.ai".utf8) + Data([0, 1]) + Data("epitaxy.other".utf8)
        try write(LevelDBFixture.log([(sequence: 1, key: otherKey, value: LevelDBFixture.latin1Value("{}"))]), to: "000004.log")

        var store = ClaudeDesktopDismissedTurnReceiptsStore(directoryURL: rootURL)
        XCTAssertEqual(store.receipts(), ClaudeDesktopDismissedTurnReceipts(toolUseIDsBySessionID: [:]))
    }

    func testMissingDirectoryKeyOrDamagedDataIsUnknown() throws {
        var missing = ClaudeDesktopDismissedTurnReceiptsStore(directoryURL: rootURL.appendingPathComponent("none"))
        XCTAssertNil(missing.receipts())

        try write(Data(repeating: 0xff, count: 200), to: "000001.ldb")
        try write(Data([1, 2, 3, 4, 5, 6, 7, 8, 9]), to: "000002.log")
        var store = ClaudeDesktopDismissedTurnReceiptsStore(directoryURL: rootURL)
        XCTAssertNil(store.receipts())

        try write(LevelDBFixture.log([(sequence: 1, key: key, value: LevelDBFixture.latin1Value("not json"))]), to: "000003.log")
        XCTAssertNil(store.receipts())
    }

    func testDecodesUTF16LocalStorageValues() {
        var value = Data([0])
        value += "{\"local_a\":[\"t\"]}".data(using: .utf16LittleEndian)!
        XCTAssertEqual(ClaudeDesktopDismissedTurnReceiptsStore.localStorageString(from: value), #"{"local_a":["t"]}"#)
        XCTAssertNil(ClaudeDesktopDismissedTurnReceiptsStore.localStorageString(from: Data([7, 0x41])))
    }

    func testSnappyCopiesBackReferences() {
        // "abcd" literal, then copy-1 of length 8 at distance 4.
        let compressed = LevelDBFixture.varint(12) + Data([3 << 2]) + Data("abcd".utf8) + Data([0x01 | (4 << 2), 4])
        XCTAssertEqual(LevelDBReader.snappyDecompress(compressed), Data("abcdabcdabcd".utf8))
        XCTAssertNil(LevelDBReader.snappyDecompress(LevelDBFixture.varint(4) + Data([0x01, 9])))
    }
}

final class ClaudeFollowUpDecisionTests: XCTestCase {
    private let wrapUpWithChoices = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_card","name":"mcp__ccd_turn__wrap_up","input":{"recap":"Done","ask":"Continue?","actions":[{"label":"Yes"}]}}]}}"#
    private let recapOnlyWrapUp = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_recap","name":"mcp__ccd_turn__wrap_up","input":{"recap":"Done"}}]}}"#
    private let wrapUpResult = #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_card","content":"shown"}]}}"#
    private let finalAnswer = #"{"type":"assistant","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Pick one."}]}}"#
    private let stopHook = #"{"type":"system","subtype":"stop_hook_summary"}"#

    private func summary(_ lines: [String]) -> ClaudeCodeTranscriptSummary {
        ClaudeCodeTranscriptParser.summarize(headLines: [], tailLines: lines.map { Substring($0) })
    }

    func testFinishedTurnKeepsTheNewestWrapUpThatOffersChoices() {
        let summary = summary([wrapUpWithChoices, wrapUpResult, finalAnswer, stopHook])
        XCTAssertEqual(summary.phase, .finished)
        XCTAssertEqual(summary.wrapUpToolUseID, "toolu_card")

        XCTAssertNil(self.summary([wrapUpWithChoices, recapOnlyWrapUp, finalAnswer]).wrapUpToolUseID)
    }

    private func session(
        wrapUpToolUseID: String? = "toolu_card",
        hasTurnWrapUp: Bool = true,
        receipts: ClaudeDesktopDismissedTurnReceipts?,
        phase: ClaudeCodeTranscriptPhase = .finished
    ) -> ClaudeCodeSession {
        var summary = ClaudeCodeTranscriptSummary()
        summary.phase = phase
        summary.wrapUpToolUseID = wrapUpToolUseID
        var record = ClaudeDesktopSessionRecord(cliSessionID: "cli")
        record.sessionID = "local_a"
        record.hasTurnWrapUp = hasTurnWrapUp
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        return ClaudeCodeSessionService.session(
            sessionID: "cli",
            transcriptPath: nil,
            modifiedAt: now,
            summary: summary,
            desktopRecord: record,
            dismissedTurnReceipts: receipts,
            now: now
        )
    }

    func testOpenCardIsAFollowUpDecisionAndClosedOrUnknownCardsStayFinished() {
        let other = ClaudeDesktopDismissedTurnReceipts(toolUseIDsBySessionID: ["local_b": ["toolu_x"]])
        let closed = ClaudeDesktopDismissedTurnReceipts(toolUseIDsBySessionID: ["local_a": ["toolu_card"]])

        let open = session(receipts: other)
        XCTAssertTrue(open.hasFollowUpDecision)
        XCTAssertEqual(open.status, .idle)

        XCTAssertFalse(session(receipts: closed).hasFollowUpDecision, "Closed with X")
        XCTAssertFalse(session(receipts: nil).hasFollowUpDecision, "Local Storage unreadable")
        let noneClosed = ClaudeDesktopDismissedTurnReceipts(toolUseIDsBySessionID: [:])
        XCTAssertTrue(session(receipts: noneClosed).hasFollowUpDecision, "No card was ever closed")
        XCTAssertFalse(session(hasTurnWrapUp: false, receipts: other).hasFollowUpDecision, "Answered with a button")
        XCTAssertFalse(session(wrapUpToolUseID: nil, receipts: other).hasFollowUpDecision, "Recap only")
        XCTAssertFalse(session(receipts: other, phase: .working).hasFollowUpDecision, "Turn still running")
    }

    func testDesktopRecordCarriesSessionIDAndTurnWrapUp() {
        let record = ClaudeDesktopSessionParser.record(
            from: Data(#"{"sessionId":"local_a","cliSessionId":"cli","turnWrapUp":{"description":"Done"}}"#.utf8)
        )
        XCTAssertEqual(record?.sessionID, "local_a")
        XCTAssertEqual(record?.hasTurnWrapUp, true)

        let cleared = ClaudeDesktopSessionParser.record(from: Data(#"{"cliSessionId":"cli","turnWrapUp":null}"#.utf8))
        XCTAssertEqual(cleared?.hasTurnWrapUp, false)
    }
}

@MainActor
final class ClaudeFollowUpDecisionPresentationTests: XCTestCase {
    private func row(followUp: Bool, status: ClaudeCodeSession.Status = .idle) -> AppStateStore.ThreadRow {
        AppDelegate.claudeThreadRow(
            for: ClaudeCodeSession(
                id: "s",
                title: "Card test",
                projectPath: "/tmp",
                gitBranch: nil,
                status: status,
                updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
                hasFollowUpDecision: followUp
            ),
            untitledTitle: ""
        )
    }

    func testFollowUpDecisionIsAMenuIndicatorOnly() {
        let followUp = row(followUp: true)
        XCTAssertTrue(followUp.hasFollowUpDecision)
        XCTAssertEqual(followUp.presentationStatus, .idle, "Notifications and the menu bar icon read the status")
        XCTAssertEqual(MenubarStatusPresentation.threadIndicator(for: followUp, hasUnreadContent: true), .followUpDecision)
        XCTAssertEqual(MenubarStatusPresentation.threadIndicatorText(for: .followUpDecision), "↪️")
        XCTAssertNotEqual(
            AppDelegate.claudeRowsDisplaySignature([followUp]),
            AppDelegate.claudeRowsDisplaySignature([row(followUp: false)])
        )

        XCTAssertEqual(MenubarStatusPresentation.threadIndicator(for: row(followUp: false), hasUnreadContent: true), .unread)
        XCTAssertNil(MenubarStatusPresentation.threadIndicator(for: row(followUp: false), hasUnreadContent: false))
    }

    func testTooltipNamesTheFollowUpDecisionInBothLanguages() {
        let followUp = row(followUp: true)
        let english = MenubarStatusPresentation.threadTooltipContent(worktreeDisplayName: "tmp", thread: followUp, language: .english)
        XCTAssertEqual(english.details, [.init(kind: .followUpDecision, text: "Follow-up decision available")])
        let korean = MenubarStatusPresentation.threadTooltipContent(worktreeDisplayName: "tmp", thread: followUp, language: .korean)
        XCTAssertEqual(korean.details.map(\.text), ["후속 결정 있음"])
        XCTAssertTrue(
            MenubarStatusPresentation.threadTooltipContent(worktreeDisplayName: "tmp", thread: row(followUp: false)).details.isEmpty
        )
    }
}

final class ClaudeFollowUpDecisionServiceTests: XCTestCase {
    private var rootURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudeFollowUpDecisionServiceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let rootURL {
            try? FileManager.default.removeItem(at: rootURL)
        }
        try super.tearDownWithError()
    }

    private func write(_ text: String, to relativePath: String, modifiedAt: Date? = nil) throws {
        let url = rootURL.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        if let modifiedAt {
            try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
        }
    }

    func testFindsACardBehindLargeEntriesAndHonorsClosedReceipts() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let prompt = #"{"type":"user","cwd":"/tmp","message":{"role":"user","content":"Show a card"}}"#
        func card(_ id: String) -> String {
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"\#(id)","name":"mcp__ccd_turn__wrap_up","input":{"ask":"Continue?","actions":[{"label":"Yes"}]}}]}}"#
        }
        let bulky = #"{"type":"api-request-blob","blob":"\#(String(repeating: "x", count: 4096))"}"#
        let done = #"{"type":"assistant","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Pick one."}]}}"#
        for (cli, toolUseID) in [("open-cli", "toolu_open"), ("closed-cli", "toolu_closed")] {
            try write(
                [prompt, card(toolUseID), bulky, done].joined(separator: "\n") + "\n",
                to: "projects/-tmp/\(cli).jsonl",
                modifiedAt: now
            )
        }
        try write(#"{"sessionId":"local_open","cliSessionId":"open-cli","turnWrapUp":{"description":"Done"}}"#, to: "desktop/acct/org/local_open.json")
        try write(#"{"sessionId":"local_closed","cliSessionId":"closed-cli","turnWrapUp":{"description":"Done"}}"#, to: "desktop/acct/org/local_closed.json")

        let localStorageURL = rootURL.appendingPathComponent("leveldb", isDirectory: true)
        try FileManager.default.createDirectory(at: localStorageURL, withIntermediateDirectories: true)
        try LevelDBFixture.log([(
            sequence: 1,
            key: ClaudeDesktopDismissedTurnReceiptsStore.storageKey,
            value: LevelDBFixture.latin1Value(#"{"local_closed":["toolu_closed"]}"#)
        )]).write(to: localStorageURL.appendingPathComponent("000003.log"))

        var configuration = ClaudeCodeSessionService.Configuration()
        configuration.tailByteCounts = [1024, 1024 * 1024]
        let projectsURL = rootURL.appendingPathComponent("projects", isDirectory: true)
        let service = ClaudeCodeSessionService(
            projectsDirectoryURLProvider: { projectsURL },
            desktopSessionsDirectoryURL: rootURL.appendingPathComponent("desktop", isDirectory: true),
            desktopLocalStorageDirectoryURL: localStorageURL,
            configuration: configuration
        )
        let sessions = await service.recentSessions(now: now)
        let followUpByID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0.hasFollowUpDecision) })

        XCTAssertEqual(followUpByID, ["open-cli": true, "closed-cli": false])
        XCTAssertTrue(sessions.allSatisfy { $0.status == .idle })

        // A user who never closed a card has no receipts key, but Local Storage still reads.
        let freshStorageURL = rootURL.appendingPathComponent("fresh-leveldb", isDirectory: true)
        try FileManager.default.createDirectory(at: freshStorageURL, withIntermediateDirectories: true)
        let otherKey = Data("_https://claude.ai".utf8) + Data([0, 1]) + Data("epitaxy.other".utf8)
        try LevelDBFixture.log([(sequence: 1, key: otherKey, value: LevelDBFixture.latin1Value("{}"))])
            .write(to: freshStorageURL.appendingPathComponent("000003.log"))
        let freshService = ClaudeCodeSessionService(
            projectsDirectoryURLProvider: { projectsURL },
            desktopSessionsDirectoryURL: rootURL.appendingPathComponent("desktop", isDirectory: true),
            desktopLocalStorageDirectoryURL: freshStorageURL,
            configuration: configuration
        )
        let freshSessions = await freshService.recentSessions(now: now)
        XCTAssertTrue(freshSessions.allSatisfy(\.hasFollowUpDecision))

        let unreadableService = ClaudeCodeSessionService(
            projectsDirectoryURLProvider: { projectsURL },
            desktopSessionsDirectoryURL: rootURL.appendingPathComponent("desktop", isDirectory: true),
            desktopLocalStorageDirectoryURL: rootURL.appendingPathComponent("missing-leveldb", isDirectory: true),
            configuration: configuration
        )
        let unreadableSessions = await unreadableService.recentSessions(now: now)
        XCTAssertFalse(unreadableSessions.contains(where: \.hasFollowUpDecision))
    }
}
