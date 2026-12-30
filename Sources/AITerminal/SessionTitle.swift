import Foundation
import SQLite3

/// 表示に使うのは、開いている会話に付いた名前だけ。本文の抜き出しや再要約はしない。
enum SessionTitle {
    private static let home = FileManager.default.homeDirectoryForCurrentUser
    static let agyDirectory = home.appendingPathComponent(".gemini/antigravity-cli")

    static func clean(_ value: String?) -> String? {
        guard let value else { return nil }
        let separators = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        let title = String(value.prefix(256)).components(separatedBy: separators)
            .filter { !$0.isEmpty }.joined(separator: " ")
        return title.isEmpty ? nil : title
    }

    /// 共有サーバーが履歴を開く場合、端末側のプロセスから会話を特定できない。
    /// その枠に届いた既知の書式から会話名だけを取り出す。
    static func fromTerminal(_ value: String?, kind: DetectedAgentKind) -> String? {
        guard let value, !value.isEmpty else { return nil }
        switch kind {
        case .codex:
            // 標準の「進捗記号 会話名 | プロジェクト名」。会話名が未設定なら区切りもない。
            guard let divider = value.range(of: " | ", options: .backwards) else { return nil }
            var name = value[..<divider.lowerBound]
            for prefix in ["● ", "[ ! ] Action Required | ", "[ . ] Action Required | "] where name.hasPrefix(prefix) {
                name = name.dropFirst(prefix.count)
            }
            if let first = name.first, "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏".contains(first), name.dropFirst().first == " " {
                name = name.dropFirst(2)
            }
            guard name != "[ ! ] Action Required", name != "[ . ] Action Required" else { return nil }
            return clean(String(name))
        case .opencode:
            guard value.hasPrefix("OC | ") else { return nil }
            return clean(String(value.dropFirst(5)))
        default:
            return nil
        }
    }

    /// 端末に出た会話名と同じ名前の会話。同名の会話が残るときは作業フォルダで絞り、一つに決まらなければ返さない。
    static func codexThread(named name: String, directory: String?, known: String?) -> String? {
        // Codex は端末のタイトルに出す会話名を48文字までに縮める。
        func matches(_ stored: String?) -> Bool {
            guard let stored = clean(stored) else { return false }
            return stored == name || (stored.count > 48 && String(stored.prefix(45)) + "..." == name)
        }
        if let known, matches(stored(kind: .codex, id: known)) { return known }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let file = home.appendingPathComponent(".codex/state_5.sqlite")
        guard sqlite3_open_v2(file.absoluteString, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return nil }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let query = "SELECT id, name, cwd FROM threads WHERE archived = 0 AND name IS NOT NULL AND coalesce(thread_source, 'user') = 'user'"
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return nil }
        var found = [(id: String, directory: String)]()
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            let values = (0..<3).map { sqlite3_column_text(statement, Int32($0)).map { String(cString: $0) } ?? "" }
            if matches(values[1]) { found.append((values[0], values[2])) }
            code = sqlite3_step(statement)
        }
        // 途中で読めなくなった結果からは決めない。
        guard code == SQLITE_DONE else { return nil }
        if found.count > 1 { found.removeAll { $0.directory != directory } }
        guard found.count == 1, let id = found.first?.id, UUID(uuidString: id) != nil else { return nil }
        return id.lowercased()
    }

    static func stored(kind: DetectedAgentKind, id: String) -> String? {
        let file: URL
        let query: String
        switch kind {
        case .codex:
            file = home.appendingPathComponent(".codex/state_5.sqlite")
            query = "SELECT substr(coalesce(nullif(trim(name), ''), title), 1, 256) FROM threads WHERE id = ?1"
        case .antigravity:
            file = agyDirectory.appendingPathComponent("conversation_summaries.db")
            query = "SELECT substr(title, 1, 256) FROM conversation_summaries WHERE conversation_id = ?1"
        case .opencode:
            file = home.appendingPathComponent(".local/share/opencode/opencode.db")
            query = "SELECT substr(title, 1, 256) FROM session WHERE id = ?1"
        case .claude, .none:
            return nil
        }

        let result = read(file.absoluteString, query: query, id: id)
        // macOS の読み取り専用接続では、最後の書き込み後に WAL と共有メモリが
        // 消えると準備時に CANTOPEN になる。更新のない間だけ本体の確定済みの値を読む。
        guard result.code == SQLITE_CANTOPEN, let before = closedFileDate(file) else { return result.title }
        let saved = read(file.absoluteString + "?immutable=1", query: query, id: id)
        return closedFileDate(file) == before ? saved.title : nil
    }

    private static func closedFileDate(_ file: URL) -> Date? {
        let manager = FileManager.default
        guard !["-wal", "-shm", "-journal"].contains(where: { manager.fileExists(atPath: file.path + $0) }),
              let attributes = try? manager.attributesOfItem(atPath: file.path) else { return nil }
        return attributes[.modificationDate] as? Date
    }

    // 更新中は待たずに次の計測で取り直す。接続は読み取り専用で毎回閉じる。
    private static func read(_ uri: String, query: String, id: String) -> (title: String?, code: Int32) {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let code = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        guard code == SQLITE_OK else { return (nil, code) }
        return id.withCString { key in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK,
                  sqlite3_bind_text(statement, 1, key, -1, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW,
                  let text = sqlite3_column_text(statement, 0) else { return (nil, sqlite3_errcode(db)) }
            return (clean(String(cString: text)), SQLITE_OK)
        }
    }
}
