import Foundation
import XCTest
@testable import AITerminal

final class AITerminalTests: XCTestCase {

    func testValidatedResumeCommandAcceptsCanonicalSafeCommands() {
        let uuid = "b62402c9-5190-4024-bdf2-8a9d30a359b3"

        XCTAssertEqual(
            AgentSessionDetector.validatedResumeCommand(
                "claude --dangerously-skip-permissions --model sonnet --resume \(uuid)",
                kind: .claude
            ),
            "claude --dangerously-skip-permissions --model sonnet --resume \(uuid)"
        )

        XCTAssertEqual(
            AgentSessionDetector.validatedResumeCommand(
                "codex resume --full-auto -m gpt-5 \(uuid)",
                kind: .codex
            ),
            "codex resume --full-auto -m gpt-5 \(uuid)"
        )

        XCTAssertEqual(
            AgentSessionDetector.validatedResumeCommand(
                "agy --sandbox --conversation \(uuid)",
                kind: .antigravity
            ),
            "agy --sandbox --conversation \(uuid)"
        )

        let openCodeID = "ses_0123456789abcdefghij012345"
        XCTAssertEqual(
            AgentSessionDetector.validatedResumeCommand(
                "opencode --auto --session \(openCodeID)",
                kind: .opencode
            ),
            "opencode --auto --session \(openCodeID)"
        )
    }

    func testValidatedResumeCommandRejectsUnsafeFlagsPromptsAndInvalidIDs() {
        let uuid = "b62402c9-5190-4024-bdf2-8a9d30a359b3"

        // Arbitrary shell characters or prompt arguments must never be replayed on resume.
        XCTAssertNil(
            AgentSessionDetector.validatedResumeCommand(
                "claude --model sonnet;rm --resume \(uuid)",
                kind: .claude
            )
        )
        XCTAssertNil(
            AgentSessionDetector.validatedResumeCommand(
                "claude --unknown-flag --resume \(uuid)",
                kind: .claude
            )
        )
        XCTAssertNil(
            AgentSessionDetector.validatedResumeCommand(
                "codex resume not-a-valid-uuid",
                kind: .codex
            )
        )
    }

    func testSessionTitleExtractsCleanTitlesFromTerminalFrames() {
        XCTAssertEqual(SessionTitle.clean("  Fix   login\n\tflow  "), "Fix login flow")
        XCTAssertNil(SessionTitle.clean("   \n\t  "))

        XCTAssertEqual(
            SessionTitle.fromTerminal("● Refactor session store | ai-terminal", kind: .codex),
            "Refactor session store"
        )
        XCTAssertEqual(
            SessionTitle.fromTerminal("⠋ Running tests | surecraft", kind: .codex),
            "Running tests"
        )
        XCTAssertEqual(
            SessionTitle.fromTerminal("[ ! ] Action Required | Fix migration | app", kind: .codex),
            "Fix migration"
        )
        XCTAssertNil(
            SessionTitle.fromTerminal("[ ! ] Action Required | app", kind: .codex)
        )
        XCTAssertEqual(
            SessionTitle.fromTerminal("OC | Update parser", kind: .opencode),
            "Update parser"
        )
    }

    func testTerminalTranscriptStripsControlSequencesAndPersists0600Log() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ai-terminal-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let logURL = dir.appendingPathComponent("current.log")
        let prevURL = dir.appendingPathComponent("previous.log")
        let transcript = TerminalTranscript(url: logURL, previousURL: prevURL)

        let sample = Array("\u{1B}]0;Window Title\u{07}\u{1B}[32mHello\u{1B}[0m, world!\r\nLine 2\rLine 3\n".utf8)
        sample.withUnsafeBufferPointer { transcript.append($0) }
        XCTAssertTrue(transcript.flush())

        let saved = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertEqual(saved, "Hello, world!\nLine 2\nLine 3\n")

        let attrs = try FileManager.default.attributesOfItem(atPath: logURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        XCTAssertEqual(perms & 0o777, 0o600)
    }

    func testDiskHistoryStorePersistsAndReloadsAppState() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ai-terminal-store-\(UUID().uuidString)")
        setenv("AI_TERMINAL_STATE_DIR", dir.path, 1)
        defer {
            unsetenv("AI_TERMINAL_STATE_DIR")
            try? FileManager.default.removeItem(at: dir)
        }

        let store = DiskHistoryStore()
        let tabID = UUID()
        let state = PersistedAppState(
            autoHibernateMinutes: 15,
            autoHibernateEnabled: true,
            perTabLimitGB: 4.0,
            selectedTabID: tabID,
            tabs: [
                PersistedTabRecord(
                    id: tabID,
                    customTitle: "Surecraft",
                    lastDisplayTitle: "Surecraft",
                    workingDirectory: "/tmp",
                    isPinned: true,
                    isHibernated: true,
                    reopens: false,
                    agentKind: .claude,
                    resumeCommand: "claude --resume b62402c9-5190-4024-bdf2-8a9d30a359b3",
                    primary: nil
                )
            ]
        )

        try store.saveState(state)
        let loaded = store.loadState()
        XCTAssertEqual(loaded?.autoHibernateMinutes, 15)
        XCTAssertEqual(loaded?.autoHibernateEnabled, true)
        XCTAssertEqual(loaded?.selectedTabID, tabID)
        XCTAssertEqual(loaded?.tabs.count, 1)
        XCTAssertEqual(loaded?.tabs.first?.customTitle, "Surecraft")
        XCTAssertEqual(loaded?.tabs.first?.isHibernated, true)
    }
}
