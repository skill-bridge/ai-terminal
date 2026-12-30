import AppKit
import CoreFoundation

/// Finder 経由の再オープンに加え、別の場所にある同じアプリや実行ファイルの直起動も
/// 先に起動したアプリに渡す。二つ目のアプリは履歴を開かず、端末も作らない。
@MainActor
final class LaunchChannel {
    struct Request: Codable {
        var directories: [String]
        var newWindow: Bool
    }

    private let port: CFMessagePort
    var isPrimary: Bool { !CFMessagePortIsRemote(port) }

    // 更新前から起動している版には受信口がない。従来のフォルダを開く操作で渡す。
    static func previousApplication() -> NSRunningApplication? {
        guard let id = Bundle.main.bundleIdentifier else { return nil }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: id).filter {
            $0.processIdentifier != getpid() && $0.activationPolicy == .regular && $0.isFinishedLaunching && !$0.isTerminated
        }
        return running.first { $0.bundleURL == Bundle.main.bundleURL } ?? running.first
    }

    static func forwardToPrevious(_ app: NSRunningApplication, directories: [String]) {
        guard !directories.isEmpty, let url = app.bundleURL else { exit(app.activate() ? 0 : 1) }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.promptsUserIfNeeded = false
        configuration.allowsRunningApplicationSubstitution = false
        NSWorkspace.shared.open(directories.map { URL(fileURLWithPath: $0, isDirectory: true) },
                                withApplicationAt: url, configuration: configuration) { opened, error in
            if error != nil || opened?.processIdentifier == getpid() { _ = app.activate() }
            exit(error == nil ? 0 : 1)
        }
    }

    init?(name: String) {
        let name = name as CFString
        if let remote = CFMessagePortCreateRemote(nil, name) {
            port = remote
        } else if let local = CFMessagePortCreateLocal(nil, name, { _, _, data, _ in
            guard let data, let request = try? JSONDecoder().decode(Request.self, from: data as Data) else { return nil }
            DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.open(request) }
            return nil
        }, nil, nil) {
            port = local
            CFMessagePortSetDispatchQueue(local, .main)
        } else if let remote = CFMessagePortCreateRemote(nil, name) {
            // 同時に起動したもう一方が先に登録した。
            port = remote
        } else {
            return nil
        }
    }

    func forward(_ request: Request) -> Bool {
        guard let data = try? JSONEncoder().encode(request) else { return false }
        return CFMessagePortSendRequest(port, 1, data as CFData, 2, 0, nil, nil) == kCFMessagePortSuccess
    }
}
