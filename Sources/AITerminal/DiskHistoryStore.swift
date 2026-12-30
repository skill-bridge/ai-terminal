import Darwin
import Foundation

public struct PersistedAppState: Codable {
    public var autoHibernateMinutes: Int
    // 旧版は未操作でも15分を保存したため、今後は有効にしたかどうかも残す。
    public var autoHibernateEnabled: Bool?
    public var perTabLimitGB: Double
    public var selectedTabID: UUID?
    public var tabs: [PersistedTabRecord]
}

public struct PersistedPaneRecord: Codable {
    public var id: UUID
    public var workingDirectory: String
    public var agentKind: DetectedAgentKind
    public var resumeCommand: String?
    public var sessionTitle: String?
    public var hasConversation: Bool?
}

public struct PersistedTabRecord: Codable {
    public var id: UUID
    public var customTitle: String?
    public var lastDisplayTitle: String
    public var workingDirectory: String
    public var isPinned: Bool
    public var isHibernated: Bool
    // 復元と同時に会話を開き直すか。休眠させたタブは false。旧版の記録には無く、復元後に
    // 開いていないだけのタブと休眠させたタブを区別できないため、無ければ開き直す。
    public var reopens: Bool?
    public var agentKind: DetectedAgentKind
    public var resumeCommand: String?
    // 旧版ではタブと履歴の識別子が異なることがある。
    public var primary: PersistedPaneRecord?
    // 旧版の右側の記録だけを読み取り、新しく保存するときには書き出さない。
    var secondary: PersistedPaneRecord?
}

/// PTYごとに、制御シーケンスの途中で区切られた場合も状態を引き継ぐ。
/// 書き込みは読み取りスレッドで完結し、画面更新待ちのデータを積み上げない。
final class TerminalTranscript: @unchecked Sendable {
    private enum Mode { case text, escape, intermediate, csi, controlString, stringEscape }
    private var mode = Mode.text
    private var afterCR = false
    private var handle: FileHandle?
    private var count: UInt64 = 0
    private let url: URL
    private let previousURL: URL
    private let lock = NSLock()
    private var lastOutput = Date()
    private var writeFailed = false
    private let limit: UInt64 = 50 * 1024 * 1024

    init(url: URL, previousURL: URL) {
        self.url = url
        self.previousURL = previousURL
    }

    var activity: (lastOutput: Date, writeFailed: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (lastOutput, writeFailed)
    }

    func append(_ bytes: UnsafeBufferPointer<UInt8>) {
        lock.lock()
        defer { lock.unlock() }
        var text = [UInt8]()
        text.reserveCapacity(bytes.count)
        for byte in bytes {
            if byte == 0x18 || byte == 0x1a {
                mode = .text
                continue
            }
            switch mode {
            case .text:
                if byte == 0x1b { mode = .escape; continue }
                if byte == 0x0a && afterCR { afterCR = false; continue }
                afterCR = byte == 0x0d
                if byte == 0x0a || afterCR { text.append(0x0a) }
                else if byte == 0x09 || (byte >= 0x20 && byte != 0x7f) { text.append(byte) }
            case .escape:
                switch byte {
                case 0x5b: mode = .csi
                case 0x5d, 0x50, 0x58, 0x5e, 0x5f: mode = .controlString
                case 0x20...0x2f: mode = .intermediate
                case 0x1b: break
                default: mode = .text
                }
            case .intermediate, .csi:
                if byte == 0x1b { mode = .escape }
                else if byte >= (mode == .csi ? 0x40 : 0x30) { mode = .text }
            case .controlString:
                if byte == 0x1b { mode = .stringEscape }
                else if byte == 0x07 { mode = .text }
            case .stringEscape:
                if byte == 0x5c || byte == 0x07 { mode = .text }
                else if byte != 0x1b { mode = .controlString }
            }
        }
        guard !text.isEmpty else { return }
        lastOutput = Date()
        do {
            if handle == nil { try openLog() }
            if count > 0 && count + UInt64(text.count) > limit {
                try handle?.close()
                handle = nil
                guard rename(url.path, previousURL.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
                try openLog()
            }
            try handle?.write(contentsOf: Data(text))
            count += UInt64(text.count)
        } catch {
            handle = nil
            writeFailed = true
        }
    }

    private func openLog() throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        count = try file.seekToEnd()
        handle = file
    }

    @discardableResult
    func flush() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        do { try handle?.synchronize() } catch { writeFailed = true }
        return !writeFailed
    }
}

public final class DiskHistoryStore {
    public let baseDirectory: URL
    public let logsDirectory: URL
    public let snapshotsDirectory: URL
    public let stateFileURL: URL

    public init() {
        let env = ProcessInfo.processInfo.environment
        if let custom = env["AI_TERMINAL_STATE_DIR"], !custom.isEmpty {
            self.baseDirectory = URL(fileURLWithPath: custom, isDirectory: true)
        } else if env["AI_TERMINAL_VERIFY"] == "1" || env["AI_TERMINAL_HEADLESS"] == "1" || env["AI_TERMINAL_SNAPSHOT"] != nil {
            self.baseDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("AITerminal-\(UUID())", isDirectory: true)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            self.baseDirectory = appSupport.appendingPathComponent("AITerminal", isDirectory: true)
        }
        self.logsDirectory = baseDirectory.appendingPathComponent("logs", isDirectory: true)
        self.snapshotsDirectory = baseDirectory.appendingPathComponent("snapshots", isDirectory: true)
        self.stateFileURL = baseDirectory.appendingPathComponent("sessions.json")
        for directory in [baseDirectory, logsDirectory, snapshotsDirectory] {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }

    public func logFileURL(for paneID: UUID) -> URL {
        logsDirectory.appendingPathComponent("\(paneID.uuidString).log")
    }

    private func previousURL(for paneID: UUID) -> URL {
        logsDirectory.appendingPathComponent("\(paneID.uuidString).prev.log")
    }

    func transcript(for paneID: UUID) -> TerminalTranscript {
        TerminalTranscript(url: logFileURL(for: paneID), previousURL: previousURL(for: paneID))
    }

    public func snapshotFileURL(for paneID: UUID) -> URL {
        snapshotsDirectory.appendingPathComponent("\(paneID.uuidString).txt")
    }

    public func saveSnapshot(paneID: UUID, text: String) throws {
        // 復元のたびに前回付けた見出しを重ねない。
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).suffix(100)
            .drop(while: { $0.trimmingCharacters(in: .whitespaces) == "── 前回の画面 ──" })
        try writePrivate(Data(lines.joined(separator: "\n").utf8), to: snapshotFileURL(for: paneID))
    }

    public func loadSnapshot(paneID: UUID) -> String? {
        let url = snapshotFileURL(for: paneID)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        // 表示専用。復元中に保存データの端末制御やクリップボード操作を再現しない。
        let lines = text.components(separatedBy: .newlines).map { line in
            String(line.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        }
        let body = lines.joined(separator: "\r\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : "\u{1b}[2m── 前回の画面 ──\r\n\(body)\u{1b}[0m\r\n\r\n"
    }

    public func removeFiles(for paneID: UUID) {
        for url in [logFileURL(for: paneID), previousURL(for: paneID), snapshotFileURL(for: paneID)] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func writePrivate(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public func saveState(_ state: PersistedAppState) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try writePrivate(enc.encode(state), to: stateFileURL)
    }

    public func loadState() -> PersistedAppState? {
        guard let data = try? Data(contentsOf: stateFileURL),
              var state = try? JSONDecoder().decode(PersistedAppState.self, from: data) else { return nil }
        // 復元の確認画面にも正しいタブ数を出す。履歴と画面は元の識別子で開く。
        state.tabs = state.tabs.flatMap { record -> [PersistedTabRecord] in
            guard let right = record.secondary else { return [record] }
            var first = record
            first.secondary = nil
            let next = PersistedTabRecord(
                id: right.id, customTitle: nil, lastDisplayTitle: right.sessionTitle ?? right.workingDirectory,
                workingDirectory: right.workingDirectory, isPinned: record.isPinned, isHibernated: true,
                agentKind: right.agentKind, resumeCommand: nil, primary: right
            )
            return [first, next]
        }
        return state
    }
}
