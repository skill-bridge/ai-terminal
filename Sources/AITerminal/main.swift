import AppKit
import Darwin
import Foundation
import GhosttyKit
import TerminalEngine

let env = ProcessInfo.processInfo.environment
let headless = env["AI_TERMINAL_HEADLESS"] == "1" || env["AI_TERMINAL_VERIFY"] == "1" || env["AI_TERMINAL_SNAPSHOT"] != nil
private let previewStore = headless ? DiskHistoryStore() : nil

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var runtime: GhosttyRuntime!
    var manager: SessionManager!
    private var controllers: [MainWindowController] = []
    private var windowController: MainWindowController! {
        controllers.first { $0.group === manager.activeGroup }
    }
    private var pendingDirectories = CommandLine.arguments.dropFirst().filter {
        !$0.hasPrefix("-") && isDirectory($0)
    }.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
    private var pendingRequests = [LaunchChannel.Request]()
    let channel: LaunchChannel
    let previousApplication: NSRunningApplication?

    init(channel: LaunchChannel) {
        self.channel = channel
        previousApplication = !headless && channel.isPrimary ? LaunchChannel.previousApplication() : nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !channel.isPrimary {
            let request = LaunchChannel.Request(directories: pendingDirectories,
                                                newWindow: CommandLine.arguments.contains("--new-window"))
            exit(channel.forward(request) ? 0 : 1)
        }
        if let previousApplication, !previousApplication.isTerminated {
            LaunchChannel.forwardToPrevious(previousApplication, directories: pendingDirectories)
            return
        }
        if previousApplication != nil { NSApp.setActivationPolicy(.regular) }
        if headless {
            GhosttyRuntime.headless = true
        }
        guard let runtime = GhosttyRuntime() else {
            FileHandle.standardError.write(Data("AITerminal: failed to initialize GhosttyRuntime\n".utf8))
            exit(1)
        }
        self.runtime = runtime
        if !headless {
            if let url = Bundle.main.url(forResource: "AITerminal", withExtension: "icns"),
               let icon = NSImage(contentsOf: url) { NSApp.applicationIconImage = icon }
            NSApp.activate(ignoringOtherApps: true)
        }

        // 確認中に届いたフォルダも、選択が済むまで開かずに待つ。
        let historyStore = previewStore ?? DiskHistoryStore()
        var saved = historyStore.loadState()
        if !headless, let count = saved?.tabs.count, count > 0 {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "前回のタブを復元しますか？"
            let detail: String
            if !pendingDirectories.isEmpty {
                detail = "指定したフォルダを開き、前回開いていたタブも順に開き直します。"
            } else if count == 1 {
                detail = "前回の作業フォルダを開きます。再開できるAIの会話があれば、続きから始めます。"
            } else {
                detail = "\(count)個のタブを一覧に戻し、前回開いていたタブをすべて順に開き直します。"
            }
            alert.informativeText = "\(detail)\n「新しく始める」を選ぶと、前回のタブは一覧から外れます。"
            alert.addButton(withTitle: "復元する")
            alert.addButton(withTitle: "新しく始める")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                break
            case .alertSecondButtonReturn:
                // 休眠時間とメモリ上限は新しいタブにも引き継ぐ。
                saved?.tabs = []
                saved?.selectedTabID = nil
            default:
                NSApp.terminate(nil)
                return
            }
        }

        self.manager = SessionManager(runtime: runtime, historyStore: historyStore)
        manager.onChange = { [weak self] in
            self?.controllers.forEach { $0.refreshStatusAndSidebar() }
        }
        runtime.onAction = { [weak self] action, _ in
            guard action == GHOSTTY_ACTION_NEW_TAB || action == GHOSTTY_ACTION_NEW_WINDOW else { return }
            let newWindow = action == GHOSTTY_ACTION_NEW_WINDOW
            DispatchQueue.main.async {
                if newWindow { self?.open(.init(directories: [], newWindow: true)) }
                else { self?.windowController?.newTabAction() }
            }
        }
        let first = makeWindow(group: manager.activeGroup)

        let dirs = pendingDirectories
        pendingDirectories = []
        manager.start(restoring: saved, openingDirectories: dirs)
        first.show()
        for request in pendingRequests { open(request) }
        pendingRequests.removeAll()

        if env["AI_TERMINAL_VERIFY"] == "1" {
            runLiveVerification()
        } else if let snapPath = env["AI_TERMINAL_SNAPSHOT"], !snapPath.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                try? self?.windowController.snapshotPNG(to: URL(fileURLWithPath: snapPath))
                NSApp.terminate(nil)
            }
        }
    }

    private func makeWindow(group: WindowTabs, nextTo window: NSWindow? = nil) -> MainWindowController {
        let controller = MainWindowController(manager: manager, group: group, headless: headless)
        if !headless, let window {
            let offset = window.frame.offsetBy(dx: 22, dy: -22)
            controller.window.setFrame(controller.window.constrainFrameRect(offset, to: window.screen), display: false)
        }
        controller.onNewWindow = { [weak self] in
            self?.open(.init(directories: [], newWindow: true))
        }
        controller.onDetachTab = { [weak self, weak controller] id in
            guard let self, let group = self.manager.detachTab(id: id) else { return }
            self.makeWindow(group: group, nextTo: controller?.window).show()
        }
        controller.onClose = { [weak self] closing in
            guard let self, self.controllers.count > 1 else { return }
            self.controllers.removeAll { $0 === closing }
            self.manager.mergeWindow(closing.group)
        }
        controllers.append(controller)
        return controller
    }

    func open(_ request: LaunchChannel.Request) {
        // 復元の確認中に届いた起動要求は選択後に一度ずつ開く。
        guard let manager, let current = windowController else {
            pendingRequests.append(request)
            return
        }
        let directory = current.group.selectedTab?.workingDirectory
        let target = request.newWindow ? makeWindow(group: manager.addWindow(), nextTo: current.window) : current
        // フォルダも別ウィンドウも指定されていなければ、タブを増やさずに今の画面を前に出す。
        for folder in request.directories.filter(isDirectory) {
            manager.createTab(in: target.group, workingDirectory: folder)
        }
        if target.group.tabs.isEmpty {
            manager.createTab(in: target.group, workingDirectory: directory)
        }
        if !headless { NSApp.activate(ignoringOtherApps: true) }
        target.show()
    }

    func application(_ sender: NSApplication, open urls: [URL]) {
        let folders = urls.filter(\.isFileURL).map(\.path).filter(isDirectory)
        guard !folders.isEmpty else { return }
        if manager == nil { pendingDirectories.append(contentsOf: folders) }
        else { open(.init(directories: folders, newWindow: false)) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let current = windowController else { return nil }
        let menu = NSMenu()
        menu.addItem(withTitle: "新規タブ", action: #selector(MainWindowController.newTabAction), keyEquivalent: "").target = current
        menu.addItem(withTitle: "新規ウィンドウ", action: #selector(MainWindowController.newWindowAction), keyEquivalent: "").target = current
        return menu
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        windowController?.show()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        manager?.shutdown()
    }

    /// Executes an end-to-end live runtime verification of:
    /// 1. App own physical footprint (`ri_phys_footprint`)
    /// 2. Multi-tab creation & background occlusion (`occlusionVisible == false`)
    /// 3. Process-tree memory tracking and manual sleep/wake
    /// 4. Survival of the sampled processes after hibernation
    private func runLiveVerification() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { exit(1) }
            let tab1 = self.manager.tabs[0]
            // The second tab runs a foreground process, not a detached job.
            let tab2 = self.manager.createTab(
                workingDirectory: FileManager.default.temporaryDirectory.path,
                initialCommand: "python3 -c 'import time; b=bytearray(24*1024*1024); time.sleep(60)'",
                select: true
            )

            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self else { exit(1) }
                self.manager.sampleAndEnforceNow()

                let appMB = Double(self.manager.appFootprintBytes) / (1024.0 * 1024.0)
                let tab1Occluded = (tab1.primarySurface?.occlusionVisible == false)
                let tab2MemBeforeMB = Double(tab2.footprintBytes) / (1024.0 * 1024.0)
                let trackedPids = tab2.latestProcesses.map(\.pid)

                // Hibernate tab2 and confirm its footprint drops to 0 MB and child processes terminate.
                self.manager.hibernateTab(id: tab2.id, reason: "動作検証休眠")

                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self else { exit(1) }
                    self.manager.sampleAndEnforceNow()
                    let tab2MemAfterMB = Double(tab2.footprintBytes) / (1024.0 * 1024.0)
                    let survivingPids = trackedPids.filter { pid in
                        pid > 1 && Darwin.kill(pid, 0) == 0
                    }

                    // Wake tab2 back up and check snapshot restoration
                    self.manager.selectTab(id: tab2.id)
                    let wokeUp = (tab2.state != .hibernated && tab2.primarySurface != nil)

                    let report = """
                    VERIFY_RESULT:
                    app_footprint_mb=\(String(format: "%.1f", appMB))
                    background_tab_occluded=\(tab1Occluded)
                    tab2_footprint_before_hibernate_mb=\(String(format: "%.1f", tab2MemBeforeMB))
                    tab2_tracked_process_count=\(trackedPids.count)
                    tab2_footprint_after_hibernate_mb=\(String(format: "%.1f", tab2MemAfterMB))
                    orphan_surviving_pids=\(survivingPids.count)
                    woke_up_cleanly=\(wokeUp)
                    """
                    FileHandle.standardOutput.write(Data((report + "\n").utf8))

                    if let snap = env["AI_TERMINAL_SNAPSHOT"], !snap.isEmpty {
                        try? self.windowController.snapshotPNG(to: URL(fileURLWithPath: snap))
                    }
                    self.manager.shutdown()
                    exit(0)
                }
            }
        }
    }
}

private func isDirectory(_ path: String) -> Bool {
    var isDirectory: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
}

// Clean inherited terminal env vars unless explicitly running headless verification.
if !headless, let res = env["GHOSTTY_RESOURCES_DIR"], !res.hasPrefix(Bundle.main.bundlePath) {
    unsetenv("GHOSTTY_RESOURCES_DIR")
}
for noisyKey in ["TERM_PROGRAM", "TERM_PROGRAM_VERSION", "ITERM_SESSION_ID", "ITERM_PROFILE", "LC_TERMINAL", "LC_TERMINAL_VERSION"] {
    unsetenv(noisyKey)
}

if ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv) != GHOSTTY_SUCCESS {
    FileHandle.standardError.write(Data("AITerminal: ghostty_init failed\n".utf8))
    exit(1)
}

var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        MainActor.assumeIsolated {
            (NSApp.delegate as? AppDelegate)?.manager?.shutdown()
        }
        exit(0)
    }
    src.resume()
    signalSources.append(src)
}

MainActor.assumeIsolated {
    var name = "jp.skillbridge.ai-terminal.open.\(getuid())"
    // 表示しない実行は保存先ごとに分ける。長いパスが受信口の名前の上限で切れないようにする。
    if let previewStore {
        var info = stat()
        guard stat(previewStore.baseDirectory.path, &info) == 0 else { exit(1) }
        name += ".headless.\(info.st_dev).\(info.st_ino)"
    }
    guard let channel = LaunchChannel(name: name) else {
        FileHandle.standardError.write(Data("AI Terminal の起動先を確認できませんでした。\n".utf8))
        exit(1)
    }
    let app = NSApplication.shared
    let delegate = AppDelegate(channel: channel)
    app.delegate = delegate
    app.setActivationPolicy(headless || !channel.isPrimary || delegate.previousApplication != nil ? .prohibited : .regular)
    withExtendedLifetime(delegate) { app.run() }
}
