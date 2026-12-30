import Darwin
import Foundation

public enum DetectedAgentKind: String, Codable, Sendable {
    case claude = "Claude"
    case codex = "Codex"
    case antigravity = "AGY"
    case opencode = "OpenCode"
    case none = ""
}

public struct DetectedAgentInfo: Codable, Sendable {
    public var kind: DetectedAgentKind
    /// 表示中の会話。再開できるかどうかは resumeCommand だけで判断する。
    public var sessionID: String?
    public var resumeCommand: String?
    public var workingDirectory: String?
    public var hasActiveBackgroundWork: Bool
    public var agentPID: pid_t? = nil
    public var confirmedIdle: Bool? = nil
    public var hasUnresolvedAgent = false
    /// 会話を一つに特定できないときも含め、枠の中で AI が開いているか。
    var hasAgent = false
    /// AI 自身の記録で、回答や作業を進めている最中と分かるか。記録が無ければ nil。
    var agentRunning: Bool?
    public var sessionTitle: String?
    var isFreshLaunch = false
}

/// 同じフォルダで複数の会話が開くため、枠内の実行元と結び付く情報だけを使う。
public enum AgentSessionDetector {
    /// 端末に届いた最新のタイトルと、その枠で直前に特定した会話。
    struct TerminalHint: Sendable {
        var title: String
        var receivedAt: Date
        var sessionID: String?
    }

    static func inspect(records: [ProcessRecord], fallbackCwd: String, terminal: TerminalHint? = nil) -> DetectedAgentInfo {
        let shell = records.first { rec in
            !rec.argv.isEmpty && ProcessTreeMonitor.isLoginShell(rec) && !records.contains { $0.pid == rec.ppid }
        }
        let launches = records.compactMap { rec in launcher(rec).map { (record: rec, launch: $0) } }
        // app-server は補助処理からも起動される。稼働・メモリの集計には残し、対話の候補から外す。
        let agents = launches.filter { !$0.launch.isCodexServer }
        // npm 版の起動元と、同じ引数で直接起動した本体だけを一組とする。
        let wrapper = agents.first { $0.launch.isWrapper }
        let native = agents.first { !$0.launch.isWrapper }
        let pair = agents.count == 2 && wrapper != nil && native != nil &&
            wrapper?.record.pid == native?.record.ppid && wrapper?.launch.kind == native?.launch.kind &&
            wrapper?.launch.arguments == native?.launch.arguments
        guard let agent = native ?? wrapper, agents.count == 1 || pair else {
            let dir = shell.flatMap { ProcessTreeMonitor.workingDirectory(of: $0.pid) }
            // Claude Code が別の AI を呼び出している間は、対話している Claude Code の記録で判断する。
            let running = agents.filter { $0.launch.kind == .claude }.compactMap { claudeRegistration($0.record) }
                .filter { $0.kind == "interactive" }.compactMap(\.isRunning)
            return DetectedAgentInfo(kind: .none, sessionID: nil, resumeCommand: nil,
                                     workingDirectory: dir ?? fallbackCwd,
                                     hasActiveBackgroundWork: records.contains { $0.pid != shell?.pid },
                                     hasUnresolvedAgent: !launches.isEmpty, hasAgent: !agents.isEmpty,
                                     agentRunning: running.isEmpty ? nil : running.contains(true))
        }

        let rec = agent.record
        let kind = agent.launch.kind
        // サーバーと同名のファイルを処理するジョブや、子のシェルも稼働中に含める。
        let active = records.contains {
            $0.pid != rec.pid && $0.pid != shell?.pid && (!pair || $0.pid != wrapper?.record.pid)
        }
        var result = DetectedAgentInfo(kind: kind, sessionID: nil, resumeCommand: nil,
                                       workingDirectory: ProcessTreeMonitor.workingDirectory(of: rec.pid) ?? fallbackCwd,
                                       hasActiveBackgroundWork: active, agentPID: rec.pid, hasAgent: true)
        // 表示名は再開用の引数に含めない。再送できない引数で起動しても会話名は読める。
        let options = parse(agent.launch.arguments, kind: kind)
        if options == nil { result.hasActiveBackgroundWork = true }

        var liveIDs = Set<String>()
        var automaticName = false
        if kind == .claude, let entry = claudeRegistration(rec) {
            guard entry.kind == "interactive" else {
                result.hasActiveBackgroundWork = true
                return result
            }
            liveIDs.insert(entry.sessionId.lowercased())
            result.agentRunning = entry.isRunning
            result.sessionTitle = SessionTitle.clean(entry.name)
            automaticName = entry.nameSource == "derived" || result.sessionTitle == nil
            switch entry.status {
            case "idle": result.confirmedIdle = true
            case "busy", "waiting", "working", "blocked": result.confirmedIdle = false
            default: break
            }
        } else if kind == .codex || kind == .antigravity {
            liveIDs = openSessionIDs(rec, kind: kind)
        }
        // Codex の履歴は共有サーバーが書くため、対話本体からは会話を特定できない。
        // この起動で端末に届いた会話名と、同じ名前の会話が一つだけのときに結び付ける。
        let start = Date(timeIntervalSince1970: Double(rec.startSec) + Double(rec.startUsec) / 1_000_000)
        if kind == .codex, let terminal, terminal.receivedAt >= start,
           let name = SessionTitle.fromTerminal(terminal.title, kind: .codex),
           let id = SessionTitle.codexThread(named: name, directory: result.workingDirectory, known: terminal.sessionID) {
            liveIDs = [id]
        }
        var resumeIDs = liveIDs
        if let id = options?.id { resumeIDs.insert(id) }
        // 親から引き継いだままの値には、端末を起動した別の会話が入り得る。
        let inherited = environmentID(rec, kind: kind)
        for child in records where child.ppid == rec.pid {
            if let id = environmentID(child, kind: kind), id != inherited {
                resumeIDs.insert(id)
            }
        }
        // 会話の切り替え後も起動引数には以前の ID が残る。表示は現在の会話を優先する。
        let displayIDs = liveIDs.isEmpty ? resumeIDs : liveIDs
        if displayIDs.count == 1, let id = displayIDs.first {
            result.sessionID = id
            if kind != .claude { result.sessionTitle = SessionTitle.stored(kind: kind, id: id) }
        } else if displayIDs.count > 1 {
            result.hasUnresolvedAgent = true
        }
        // Claude Code は最初の入力前にも会話番号とフォルダ由来の名前を割り当てる。
        // 起動時に依頼や再開先を渡した場合と、子処理が別の会話を示す場合は残す。
        if let options, options.id == nil, !(kind == .codex && agent.launch.arguments.contains("resume")),
           resumeIDs == liveIDs {
            result.isFreshLaunch = liveIDs.isEmpty || (kind == .claude && automaticName)
        }
        // 補助処理の app-server を伴うタブと、会話を一つに特定できないタブは休眠させない。
        guard launches.count == agents.count, let options, let id = result.sessionID else { return result }
        result.resumeCommand = command(kind: kind, flags: options.flags, id: id)
        return result
    }

    public static func isPrimaryAgentProcess(_ rec: ProcessRecord) -> Bool {
        classifyAgent(rec) != .none
    }

    public static func classifyAgent(_ rec: ProcessRecord) -> DetectedAgentKind {
        guard let launch = launcher(rec), !launch.isCodexServer else { return .none }
        return launch.kind
    }

    // 定期更新の前でも、シェルに戻った直後の Ctrl+C は通常の割り込みにする。
    static func isForegroundCodex(_ pid: pid_t) -> Bool {
        guard pid > 1 else { return false }
        let argv = ProcessTreeMonitor.arguments(of: pid)
        guard let first = argv.first else { return false }
        return launcher((first as NSString).lastPathComponent, argv: argv)?.kind == .codex
    }

    private struct Launch {
        let kind: DetectedAgentKind
        let isWrapper: Bool
        let arguments: ArraySlice<String>
        var isCodexServer: Bool { kind == .codex && arguments.first == "app-server" }
    }

    private static func launcher(_ rec: ProcessRecord) -> Launch? {
        launcher(rec.executableName, argv: rec.argv)
    }

    private static func launcher(_ executableName: String, argv: [String]) -> Launch? {
        guard !argv.isEmpty else { return nil }
        let kind: DetectedAgentKind
        var args = argv.dropFirst()
        var wrapper = false
        switch executableName {
        case "claude": kind = .claude
        case "codex": kind = .codex
        case "agy", "antigravity": kind = .antigravity
        case "opencode": kind = .opencode
        case "node", "nodejs", "bun":
            guard let script = args.popFirst() else { return nil }
            wrapper = true
            if script.hasSuffix("/@anthropic-ai/claude-code/cli.js") {
                kind = .claude
            } else if script.hasSuffix("/@openai/codex/bin/codex.js") {
                kind = .codex
            } else if script.hasSuffix("/opencode-ai/bin/opencode") {
                kind = .opencode
            } else {
                return nil
            }
        default: return nil
        }
        return Launch(kind: kind, isWrapper: wrapper, arguments: args)
    }

    private static func environmentID(_ rec: ProcessRecord, kind: DetectedAgentKind) -> String? {
        let value: String?
        switch kind {
        case .claude: value = rec.claudeSessionID
        case .codex: value = rec.codexThreadID
        case .antigravity: value = rec.antigravityConversationID
        case .opencode: value = rec.openCodeSessionID
        case .none: return nil
        }
        return value.flatMap { sessionID($0, kind: kind) }
    }

    private struct ClaudeRegistration: Decodable {
        let pid: pid_t
        let sessionId: String
        let kind: String
        let status: String?
        let name: String?
        let nameSource: String?

        var isRunning: Bool? {
            switch status {
            case "busy", "working": true
            case "idle", "waiting", "blocked": false
            default: nil
            }
        }
    }

    private static func claudeRegistration(_ rec: ProcessRecord) -> ClaudeRegistration? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/sessions/\(rec.pid).json")
        let start = Date(timeIntervalSince1970: Double(rec.startSec) + Double(rec.startUsec) / 1_000_000)
        guard let metadata = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]),
              metadata.isRegularFile == true, metadata.isSymbolicLink != true,
              let modified = metadata.contentModificationDate, modified >= start,
              let data = try? Data(contentsOf: url),
              let entry = try? JSONDecoder().decode(ClaudeRegistration.self, from: data),
              entry.pid == rec.pid, sessionID(entry.sessionId, kind: .claude) != nil else { return nil }
        return entry
    }

    // 参照しただけの別会話を拾わないよう、本体の書き込み先と監視先だけを調べる。
    private static func openSessionIDs(_ rec: ProcessRecord, kind: DetectedAgentKind) -> Set<String> {
        let required = proc_pidinfo(rec.pid, PROC_PIDLISTFDS, 0, nil, 0)
        let stride = MemoryLayout<proc_fdinfo>.stride
        guard required > 0 else { return [] }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(required) / stride + 1)
        let bytes = fds.withUnsafeMutableBytes {
            proc_pidinfo(rec.pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard bytes > 0, Int(bytes) < fds.count * stride else { return [] }
        var ids = Set<String>()
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        for fd in fds[..<(Int(bytes) / stride)] where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            guard proc_pidfdinfo(rec.pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { continue }
            let writing = info.pfi.fi_openflags & UInt32(FWRITE) != 0
            let watching = kind == .antigravity && info.pfi.fi_openflags & UInt32(O_EVTONLY) != 0
            guard writing || watching else { continue }
            let path = withUnsafeBytes(of: info.pvip.vip_path) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if kind == .codex, let id = rolloutThreadID(path) {
                ids.insert(id)
            } else if watching {
                // 同じ会話をもう一つの端末で開くとロックは先の端末にしかない。
                // 各端末が変更通知を受け取る会話直下のディレクトリに限る。
                let root = SessionTitle.agyDirectory.path + "/brain/"
                guard path.hasPrefix(root), let id = sessionID(String(path.dropFirst(root.count)), kind: kind) else { continue }
                ids.insert(id)
            } else if kind == .antigravity, path.hasSuffix(".lock") {
                let url = URL(fileURLWithPath: path)
                guard url.deletingLastPathComponent().path == SessionTitle.agyDirectory.appendingPathComponent("presence").path,
                      let id = sessionID(url.deletingPathExtension().lastPathComponent, kind: kind) else { continue }
                ids.insert(id)
            }
        }
        return ids
    }

    private static func rolloutThreadID(_ path: String) -> String? {
        guard path.hasSuffix(".jsonl") else { return nil }
        let parts = path.split(separator: "/")
        guard parts.count >= 5, parts[parts.count - 5] == "sessions", let name = parts.last,
              name.hasPrefix("rollout-") else { return nil }
        // 履歴を巻き戻した場合も「会話ID_履歴ID」の前半で同じ会話を再開する。
        let date = parts.suffix(4).dropLast().joined(separator: "-")
        let body = name.dropFirst("rollout-".count).dropLast(".jsonl".count)
        guard date.utf8.count == 10, body.hasPrefix(date + "T"),
              body.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}-"#, options: .regularExpression) != nil
        else { return nil }
        let ids = body.dropFirst(20).split(separator: "_", omittingEmptySubsequences: false)
        guard ids.count == 1 || (ids.count == 2 && UUID(uuidString: String(ids[1])) != nil) else { return nil }
        return sessionID(String(ids[0]), kind: .codex)
    }

    private static func sessionID(_ value: String, kind: DetectedAgentKind) -> String? {
        if kind == .opencode {
            guard value.hasPrefix("ses_"), value.utf8.count == 30,
                  value.dropFirst(4).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
            return value
        }
        guard value.utf8.count == 36, UUID(uuidString: value) != nil else { return nil }
        return value.lowercased()
    }

    private struct Options {
        var id: String?
        var flags = [String]()
    }

    /// 対話用の起動引数だけを解釈する。プロンプト、分岐、非対話実行の引数は再送しない。
    private static func parse(_ arguments: ArraySlice<String>, kind: DetectedAgentKind) -> Options? {
        let idOptions: Set<String>
        let switches: Set<String>
        let parameters: Set<String>
        switch kind {
        case .claude:
            idOptions = ["--resume", "-r", "--session-id"]
            switches = ["--dangerously-skip-permissions", "--allow-dangerously-skip-permissions", "--verbose", "--chrome", "--no-chrome"]
            parameters = ["--model", "--permission-mode", "--effort", "--agent"]
        case .codex:
            idOptions = []
            switches = ["--full-auto", "--yolo", "--dangerously-bypass-approvals-and-sandbox", "--search", "--no-alt-screen", "--no-daemon"]
            parameters = ["-m", "--model", "-s", "--sandbox", "-a", "--ask-for-approval", "-p", "--profile"]
        case .antigravity:
            idOptions = ["--conversation", "--resume", "-r"]
            switches = ["--dangerously-skip-permissions", "--sandbox", "--no-server", "--server"]
            parameters = ["--mode", "--model", "--effort", "--agent", "--project"]
        case .opencode:
            idOptions = ["--session", "-s"]
            switches = ["--auto", "--mini"]
            parameters = ["-m", "--model", "--agent"]
        case .none: return nil
        }

        var options = Options()
        var args = arguments
        var codexResume = false
        while let token = args.popFirst() {
            if kind == .codex, !codexResume, token == "resume" {
                codexResume = true
            } else if switches.contains(token) {
                // 起動役が毎回足す引数を、再開のたびに重ねない。
                if !options.flags.contains(token) { options.flags.append(token) }
            } else if codexResume, options.id == nil, let id = sessionID(token, kind: kind) {
                options.id = id
            } else {
                let parts = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let part = parts.first else { return nil }
                let key = String(part)
                let argument = parts.count == 2 ? String(parts[1]) : args.popFirst()
                guard let value = argument else { return nil }
                if idOptions.contains(key), options.id == nil, let id = sessionID(value, kind: kind) {
                    options.id = id
                } else if parameters.contains(key), let first = value.first, first.isLetter || first.isNumber,
                          value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "/-_.,:@%+".contains($0)) }) {
                    options.flags += [key, value]
                } else {
                    return nil
                }
            }
        }
        return options
    }

    private static func command(kind: DetectedAgentKind, flags: [String], id: String) -> String? {
        let parts: [String]
        switch kind {
        case .claude: parts = ["claude"] + flags + ["--resume", id]
        case .codex: parts = ["codex", "resume"] + flags + [id]
        case .antigravity: parts = ["agy"] + flags + ["--conversation", id]
        case .opencode: parts = ["opencode"] + flags + ["--session", id]
        case .none: return nil
        }
        return parts.joined(separator: " ")
    }

    /// 保存済みの起動文も再構成し、明示した会話と許可した設定だけが残る場合に使う。
    public static func validatedResumeCommand(_ value: String?, kind: DetectedAgentKind) -> String? {
        guard let value else { return nil }
        let words = value.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard let options = parse(words.dropFirst(), kind: kind), let id = options.id,
              let rebuilt = command(kind: kind, flags: options.flags, id: id),
              rebuilt == value else { return nil }
        return rebuilt
    }
}
