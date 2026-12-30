import AppKit
import Foundation
import TerminalEngine

public enum TabRunState: Equatable {
    case working, waitingInput, hibernated, frozenByLimit, shell

    public var label: String {
        switch self {
        case .working: return "稼働中"
        case .waitingInput: return "入力待ち"
        case .hibernated: return "休眠中"
        case .frozenByLimit: return "一時停止中"
        case .shell: return "シェル"
        }
    }
}

private extension ProcessRecord {
    func matches(_ other: ProcessRecord) -> Bool {
        pid == other.pid && startSec == other.startSec && startUsec == other.startUsec
    }
}

/// 同じタブで履歴を引き継ぎ、起動のたびに処理の識別子を変える。
@MainActor
fileprivate final class TerminalPane {
    let id: UUID
    var launchID = UUID()
    var workingDirectory: String
    var agentKind: DetectedAgentKind = .none
    var sessionTitle: String?
    // AI を終了してシェルに戻っても、対話したタブの履歴は一括で消さない。
    var hasConversation = false
    var hasPendingInput = false
    var lastSubmitAt = Date.distantPast
    private var titleSessionID: String?
    private var terminalTitleSince = Date.distantPast
    var resumeCommand: String?
    var surface: SurfaceView?
    var scroller: SurfaceScroller?
    var transcript: TerminalTranscript?
    var startedAt = Date()
    var lastInputAt = Date()
    var status: SurfaceView.ProgramStatus?
    // 休眠の判定に使う status は入力のたびに消える。一覧の表示には、入力中も最後の知らせを使う。
    var lastReport: SurfaceView.ProgramStatus?
    var processes: [ProcessRecord] = []
    var currentAgent: ProcessRecord?
    var hasWork = false
    var unresolvedAgent = false
    var startingResume = false
    // 会話を開き直したが、AI がすぐに終わってシェルに戻っている。
    private var resuming = false
    private var resumeFailed = false
    var hasAgent = false
    // MCP サーバーなどの補助処理が常駐しているだけの待機中とは分け、AI が動いている間だけ true にする。
    var agentRunning = false
    private var outputSince: Date?
    var idleSince: Date?

    init(id: UUID = UUID(), workingDirectory: String) {
        self.id = id
        self.workingDirectory = workingDirectory
    }

    convenience init(restoring record: PersistedPaneRecord) {
        self.init(id: record.id, workingDirectory: record.workingDirectory)
        agentKind = record.agentKind
        sessionTitle = SessionTitle.clean(record.sessionTitle)
        resumeCommand = AgentSessionDetector.validatedResumeCommand(record.resumeCommand, kind: agentKind)
        hasConversation = record.hasConversation ?? (agentKind != .none || sessionTitle != nil || record.resumeCommand != nil)
    }

    var record: PersistedPaneRecord {
        PersistedPaneRecord(id: id, workingDirectory: workingDirectory, agentKind: agentKind,
                            resumeCommand: resumeCommand, sessionTitle: sessionTitle, hasConversation: hasConversation)
    }

    var query: (id: UUID, ttyPaths: [String]) {
        (launchID, [surface?.ttyPath].compactMap { $0 })
    }

    var terminalHint: AgentSessionDetector.TerminalHint? {
        surface.map { .init(title: $0.title, receivedAt: $0.titleReceivedAt, sessionID: titleSessionID) }
    }

    func receivedInput() {
        lastInputAt = Date()
        status = nil
        idleSince = nil
    }

    // 状態を知らせない AI は、出力が続いている間を動作中とみなす。入力した文字の表示や単発の再描画は数えない。
    private func outputContinues(now: Date) -> Bool {
        guard let last = transcript?.activity.lastOutput, now.timeIntervalSince(last) < 4,
              last.timeIntervalSince(lastInputAt) > 1 else {
            outputSince = nil
            return false
        }
        let since = outputSince ?? last
        outputSince = since
        return last.timeIntervalSince(since) >= 2
    }

    func beginLaunch(resuming: Bool) {
        startingResume = resuming
        self.resuming = resuming
        resumeFailed = false
    }

    func resetActivity() {
        lastReport = nil
        hasAgent = false
        agentRunning = false
        outputSince = nil
    }

    func update(_ metrics: TabProcessMetrics, now: Date, detection: DetectedAgentInfo? = nil) {
        let records = metrics.processes
        let detected = detection ?? AgentSessionDetector.inspect(records: records, fallbackCwd: workingDirectory, terminal: terminalHint)
        let agent = records.first { $0.pid == detected.agentPID }
        // 再開直後や計測に失敗したときは、会話が終了したとみなさず、休眠もさせない。
        let unreadable = currentAgent.map { previous in
            records.isEmpty || records.contains { $0.argv.isEmpty && previous.matches($0) }
        } ?? false
        if agent == nil && (unreadable || (startingResume && now.timeIntervalSince(startedAt) < 15)) {
            processes = records
            unresolvedAgent = true
            hasWork = true
            idleSince = nil
            return
        }
        let sameAgent = agent.map { currentAgent?.matches($0) == true && agentKind == detected.kind } ?? false
        let resumed = startingResume && resumeCommand != nil && resumeCommand == detected.resumeCommand
        // 開き直した直後に AI が終わったときは、会話を閉じたのではなく再開に失敗している。
        // 再開先を消さずに残し、休眠して選び直すか、次にアプリを起動したときに再び開く。
        if detected.hasAgent { resumeFailed = false }
        else if resumeCommand != nil, startingResume || (resuming && now.timeIntervalSince(startedAt) < 30) { resumeFailed = true }
        startingResume = false
        unresolvedAgent = detected.hasUnresolvedAgent || records.contains { $0.argv.isEmpty }
        if !sameAgent {
            titleSessionID = nil
            if !resumed && !resumeFailed { sessionTitle = nil }
            if currentAgent != nil {
                status = nil
                idleSince = nil
            }
        }
        if resumeCommand != detected.resumeCommand { idleSince = nil }
        currentAgent = agent
        processes = records
        if let cwd = detected.workingDirectory { workingDirectory = cwd }
        if !resumeFailed {
            agentKind = detected.kind
            resumeCommand = detected.resumeCommand
        }
        hasWork = detected.hasActiveBackgroundWork || records.contains(where: \.isStopped)
        hasAgent = detected.hasAgent
        let outputContinues = outputContinues(now: now)
        agentRunning = detected.agentRunning ?? outputContinues
        guard let agent, agentKind != .none else {
            idleSince = nil
            return
        }

        let processStart = Date(timeIntervalSince1970: Double(agent.startSec) + Double(agent.startUsec) / 1_000_000)
        // Codex のように端末へ状態を知らせる AI は、その知らせを優先する。前に動かした AI の知らせは使わない。
        if detected.agentRunning == nil, let lastReport, lastReport.at >= processStart, lastReport.state != .clear {
            agentRunning = lastReport.state == .working
        }
        // 同じ会話なら、保存中に名前を読めなくても直前の表示を保つ。切り替え前の通知は使わない。
        if !sameAgent { terminalTitleSince = processStart }
        if let old = titleSessionID, let new = detected.sessionID, old != new {
            sessionTitle = nil
            terminalTitleSince = now
        }
        if detected.hasUnresolvedAgent { sessionTitle = nil }
        if let id = detected.sessionID { titleSessionID = id }
        let terminalTitle = surface.flatMap { view in
            view.titleReceivedAt >= terminalTitleSince ? SessionTitle.fromTerminal(view.title, kind: agentKind) : nil
        }
        // 共有サーバーを使う Codex では、端末に届いた名前が今選んでいる会話を示す。
        let name = agentKind == .codex ? terminalTitle ?? detected.sessionTitle : detected.sessionTitle ?? terminalTitle
        if let name { sessionTitle = name }

        // Codex の状態通知は同じ起動のものだけを使う。承認待ちは一覧に出すが休眠させない。
        let reported = status.flatMap { event -> SurfaceView.ProgramStatus.State? in
            guard agentKind == .codex, event.app.lowercased() == "codex",
                  event.at >= processStart, event.at >= lastInputAt else { return nil }
            return event.state
        }
        // シェルから AI を起動したときの改行と、起動後に AI へ送った入力を区別する。
        if !detected.isFreshLaunch || lastSubmitAt >= processStart || (agentKind != .claude && sessionTitle != nil) ||
            detected.confirmedIdle == false || reported == .working || reported == .done || reported == .blocked {
            hasConversation = true
        }
        let confirmed = detected.confirmedIdle ?? (reported == .idle || reported == .done)
        guard confirmed, !hasWork, resumeCommand != nil, let activity = transcript?.activity,
              !activity.writeFailed, metrics.cpuPercent < 1,
              records.allSatisfy({ $0.footprintBytes > 0 && !$0.argv.isEmpty }) else {
            idleSince = nil
            return
        }
        // 低負荷・無出力だけでは休眠させない。待機を確認した後の入出力でも時計を戻す。
        idleSince = max(idleSince ?? now, max(activity.lastOutput, lastInputAt))
    }
}

@MainActor
public final class TabSession {
    public let id: UUID
    public var customTitle: String?
    public var isPinned = false
    public var state: TabRunState = .shell
    public var footprintBytes: UInt64 = 0
    public var cpuPercent: Double = 0
    fileprivate let pane: TerminalPane
    fileprivate var frozen: [ProcessRecord] = []
    fileprivate var overLimitSince: Date?
    fileprivate var backgroundSince: Date?
    // 終了時に開いていたか、復元の順番を待っているタブ。休眠させたときだけ外す。
    fileprivate var reopens = true

    fileprivate init(id: UUID, pane: TerminalPane) {
        self.id = id
        self.pane = pane
    }

    public var latestProcesses: [ProcessRecord] { pane.processes }
    public var workingDirectory: String { pane.workingDirectory }
    public var primarySurface: SurfaceView? { pane.surface }
    public var primaryScroller: SurfaceScroller? { pane.scroller }
    public var agentKind: DetectedAgentKind { pane.agentKind }
    var isAgentRunning: Bool { state == .working && pane.hasAgent }

    public var displayTitle: String {
        if let custom = customTitle, !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return custom }
        if let title = pane.sessionTitle { return title }
        let folder = (pane.workingDirectory as NSString).lastPathComponent
        return folder.isEmpty ? "ターミナル" : folder
    }

    fileprivate var safeIdleSince: Date? {
        guard state == .waitingInput, !isPinned, let backgroundSince,
              let idleSince = pane.idleSince else { return nil }
        return max(backgroundSince, idleSince)
    }

    fileprivate func updateState() {
        if !frozen.isEmpty { state = .frozenByLimit }
        else if pane.hasAgent { state = pane.agentRunning ? .working : .waitingInput }
        else if pane.hasWork { state = .working }
        else { state = .shell }
    }

    fileprivate func canCloseBeforeConversation(_ metrics: TabProcessMetrics) -> Bool {
        guard !pane.hasConversation, !pane.hasPendingInput, !pane.startingResume, frozen.isEmpty else { return false }
        guard let surface = pane.surface else { return state == .hibernated && metrics.processes.isEmpty }
        guard !metrics.processes.isEmpty, !metrics.processes.contains(where: \.isStopped) else { return false }
        let detected = AgentSessionDetector.inspect(records: metrics.processes, fallbackCwd: workingDirectory,
                                                    terminal: pane.terminalHint)
        pane.update(metrics, now: Date(), detection: detected)
        updateState()
        guard !pane.hasConversation, !pane.unresolvedAgent else { return false }
        let foreground = surface.foregroundPID
        guard let agent = pane.currentAgent else {
            return state == .shell && metrics.processes.first?.pgid == foreground
        }
        guard agent.pgid == foreground else { return false }
        // Claude Code は入力前にも同じ処理グループで補助機能を起動する。
        if agentKind == .claude {
            return detected.confirmedIdle == true && metrics.processes.allSatisfy {
                $0.pgid == foreground || (ProcessTreeMonitor.isLoginShell($0) && $0.foregroundGroup == foreground)
            }
        }
        return !pane.hasWork
    }
}

/// 定期計測で全処理を列挙している間も、画面の入力と描画を続ける。
private actor PeriodicSampler {
    struct Request: Sendable {
        let id: UUID
        let ttyPaths: [String]
        let directory: String
        let terminal: AgentSessionDetector.TerminalHint?
        let live: Bool
    }

    private let monitor = ProcessTreeMonitor()

    func sample(_ requests: [Request]) -> (ProcessTreeMonitor.Snapshot, [UUID: DetectedAgentInfo]) {
        let snapshot = monitor.sample(tabs: requests.map { ($0.id, $0.ttyPaths) })
        var detections = [UUID: DetectedAgentInfo]()
        for request in requests where request.live {
            guard let metrics = snapshot.perTab[request.id] else { continue }
            detections[request.id] = AgentSessionDetector.inspect(records: metrics.processes,
                fallbackCwd: request.directory, terminal: request.terminal)
        }
        return (snapshot, detections)
    }
}

/// ウィンドウごとに表示するタブと選択を持ち、端末の計測と保存は全体で一度だけ行う。
@MainActor
public final class WindowTabs {
    public fileprivate(set) var tabs: [TabSession] = []
    public fileprivate(set) var selectedTabID: UUID?
    public var selectedTab: TabSession? { tabs.first { $0.id == selectedTabID } }
    var onSelectionChange: (() -> Void)?
    var onEmpty: (() -> Void)?
}

@MainActor
public final class SessionManager {
    public let runtime: GhosttyRuntime
    public let historyStore: DiskHistoryStore
    public let processMonitor = ProcessTreeMonitor()
    private var groups = [WindowTabs()]
    public var tabs: [TabSession] { groups.flatMap(\.tabs) }
    public var activeGroup: WindowTabs { groups[0] }
    public var autoHibernateMinutes = 0 {
        didSet { if !restoring { persistState(); onChange?() } }
    }
    public var perTabLimitGB = 4.0 {
        didSet {
            for tab in tabs { tab.overLimitSince = nil }
            lastBannerMessage = nil
            if !restoring { persistState(); onChange?() }
        }
    }
    public private(set) var appFootprintBytes: UInt64 = 0
    public private(set) var totalTabsFootprintBytes: UInt64 = 0
    public private(set) var systemPressure: SystemMemoryPressure = .normal
    public private(set) var lastBannerMessage: String? {
        didSet { bannerExpires = Date().addingTimeInterval(12) }
    }
    private var bannerExpires = Date.distantPast
    public var onChange: (() -> Void)?
    private var monitorTimer: Timer?
    private let sampler = PeriodicSampler()
    private var inFlight: Task<Void, Never>?
    private var restoring = false
    private var shuttingDown = false
    private var reopening: Task<Void, Never>?

    public init(runtime: GhosttyRuntime, historyStore: DiskHistoryStore = DiskHistoryStore()) {
        self.runtime = runtime
        self.historyStore = historyStore
        runtime.onCloseSurface = { [weak self] view, _ in
            Task { @MainActor in self?.handleSurfaceClosed(view) }
        }
    }

    // 最後に操作したウィンドウに、Finder や Dock からのタブを追加する。
    func activate(_ group: WindowTabs) {
        guard let index = groups.firstIndex(where: { $0 === group }), index != 0 else { return }
        groups.remove(at: index)
        groups.insert(group, at: 0)
        persistState()
    }

    func addWindow() -> WindowTabs {
        let group = WindowTabs()
        groups.insert(group, at: 0)
        return group
    }

    func detachTab(id: UUID) -> WindowTabs? {
        guard let source = group(containing: id), source.tabs.count > 1,
              let index = source.tabs.firstIndex(where: { $0.id == id }) else { return nil }
        // 端末そのものを引き継ぐ。起動し直すと実行中の処理と入力中の文字が失われる。
        let destination = addWindow()
        destination.tabs.append(source.tabs.remove(at: index))
        if source.selectedTabID == id {
            selectTab(id: source.tabs[min(index, source.tabs.count - 1)].id)
        }
        selectTab(id: id)
        return destination
    }

    // ウィンドウを閉じても、タブとその中で動いている作業を残す。
    func mergeWindow(_ group: WindowTabs) {
        guard !shuttingDown, groups.count > 1,
              let index = groups.firstIndex(where: { $0 === group }) else { return }
        groups.remove(at: index)
        for tab in group.tabs { hide(tab) }
        activeGroup.tabs.append(contentsOf: group.tabs)
        group.tabs.removeAll()
        group.selectedTabID = nil
        persistState()
        onChange?()
    }

    private func group(containing id: UUID) -> WindowTabs? {
        groups.first { $0.tabs.contains { $0.id == id } }
    }

    public func start(restoring saved: PersistedAppState?, openingDirectories: [String] = []) {
        if let saved {
            restoring = true
            let enabled = saved.autoHibernateEnabled ?? (saved.autoHibernateMinutes != 15)
            autoHibernateMinutes = enabled ? max(0, saved.autoHibernateMinutes) : 0
            perTabLimitGB = min(1024, max(0, saved.perTabLimitGB))
            for rec in saved.tabs {
                let pane = rec.primary.map(TerminalPane.init(restoring:)) ??
                    TerminalPane(id: rec.id, workingDirectory: rec.workingDirectory)
                let tab = TabSession(id: rec.id, pane: pane)
                tab.customTitle = rec.customTitle
                tab.isPinned = rec.isPinned
                tab.state = .hibernated
                tab.reopens = rec.reopens ?? true
                if rec.primary == nil && rec.agentKind != .none {
                    pane.hasConversation = true
                    lastBannerMessage = "以前の版で保存した会話は作業フォルダだけを復元します"
                }
                activeGroup.tabs.append(tab)
            }
            restoring = false
            if openingDirectories.isEmpty,
               let target = tabs.first(where: { $0.id == saved.selectedTabID }) ?? tabs.first {
                selectTab(id: target.id)
            }
        }
        for dir in openingDirectories { createTab(workingDirectory: dir) }
        if tabs.isEmpty { createTab(workingDirectory: Self.defaultStartingDirectory()) }
        reopenTabs()
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scheduleSample() }
        }
        scheduleSample()
    }

    /// 前回開いていたタブを、一覧の順に一つずつ裏で開く。シェルだけのタブと再開先の無いタブは作業フォルダを開く。
    /// 起動の負荷が一度に重ならないよう間を空ける。
    private func reopenTabs() {
        let ids = tabs.filter(\.reopens).map(\.id)
        reopening = Task { [weak self] in
            for id in ids {
                guard let self, !Task.isCancelled, !self.shuttingDown else { return }
                // 待つ間に選んで開いたタブ、閉じたタブ、休眠させたタブは飛ばす。
                guard let tab = self.tabs.first(where: { $0.id == id }), tab.state == .hibernated, tab.reopens else { continue }
                self.wakeTab(tab)
                // 表示中の端末と同じ大きさで始め、選んだときに画面の折り返しが変わらないようにする。
                if let shown = self.group(containing: id)?.selectedTab?.primarySurface {
                    tab.primarySurface?.matchGeometry(of: shown)
                }
                self.hide(tab)
                self.persistState()
                self.onChange?()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    @discardableResult
    public func createTab(in group: WindowTabs? = nil, workingDirectory: String? = nil, initialCommand: String? = nil, select: Bool = true) -> TabSession {
        let group = group ?? activeGroup
        let dir = workingDirectory ?? group.selectedTab?.workingDirectory ?? Self.defaultStartingDirectory()
        let pane = TerminalPane(workingDirectory: Self.isDirectory(dir) ? dir : FileManager.default.homeDirectoryForCurrentUser.path)
        let tab = TabSession(id: pane.id, pane: pane)
        group.tabs.append(tab)
        if !spawn(pane, command: initialCommand) { tab.state = .hibernated }
        if select { selectTab(id: tab.id) }
        else {
            hide(tab)
            persistState()
            onChange?()
        }
        return tab
    }

    private func hide(_ tab: TabSession) {
        if tab.backgroundSince == nil { tab.backgroundSince = Date() }
        tab.primarySurface?.setOcclusion(visible: false)
        tab.primarySurface?.focusDidChange(false)
    }

    public func selectTab(id: UUID) {
        guard let group = group(containing: id), let target = group.tabs.first(where: { $0.id == id }) else { return }
        for tab in group.tabs where tab.id != id { hide(tab) }
        group.selectedTabID = id
        target.backgroundSince = nil
        lastBannerMessage = nil
        if target.state == .hibernated { wakeTab(target) }
        persistState()
        group.onSelectionChange?()
        onChange?()
    }

    public func closeTab(id: UUID) {
        guard let group = group(containing: id), let tab = group.tabs.first(where: { $0.id == id }) else { return }
        let fresh = processMonitor.sample(tabs: [tab.pane.query], updateCPU: false)
        let processes = fresh.perTab[tab.pane.launchID]?.processes ?? []
        closeTabs(in: group) { $0.id == id ? processes : nil }
    }

    public func closeUnstartedTabs() {
        let fresh = processMonitor.sample(tabs: tabs.map(\.pane.query), updateCPU: false)
        var count = 0
        // 全タブが対象なら、最後に操作したウィンドウに新しいタブを開く。
        for group in groups.reversed() {
            closeTabs(in: group) { tab in
                guard let metrics = fresh.perTab[tab.pane.launchID], tab.canCloseBeforeConversation(metrics) else { return nil }
                count += 1
                return metrics.processes
            }
        }
        lastBannerMessage = count == 0 ? "まとめて閉じられるタブはありません" : "対話前のタブを\(count)個閉じました"
        onChange?()
    }

    // 次の選択先は対象をすべて取り除いてから決める。閉じる途中のタブを再開させない。
    private func closeTabs(in group: WindowTabs, processesToStop: (TabSession) -> [ProcessRecord]?) {
        var remaining = [TabSession]()
        var nextIndex: Int?
        for tab in group.tabs {
            guard let processes = processesToStop(tab) else { remaining.append(tab); continue }
            if group.selectedTabID == tab.id { nextIndex = remaining.count }
            stop(tab, processes: processes)
            historyStore.removeFiles(for: tab.pane.id)
        }
        guard remaining.count != group.tabs.count else { return }
        group.tabs = remaining
        if group.tabs.isEmpty {
            if groups.count > 1 { group.onEmpty?() }
            else { createTab(in: group, workingDirectory: Self.defaultStartingDirectory()) }
        } else if let nextIndex { selectTab(id: group.tabs[min(nextIndex, group.tabs.count - 1)].id) }
        else { persistState(); onChange?() }
    }

    public func togglePin(id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        tab.isPinned.toggle()
        if tab.backgroundSince != nil { tab.backgroundSince = Date() }
        persistState()
        onChange?()
    }

    public func renameTab(id: UUID, newTitle: String?) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        let trimmed = newTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        tab.customTitle = (trimmed?.isEmpty == false) ? trimmed : nil
        persistState()
        onChange?()
    }

    public func flushHistory(id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        if tab.pane.transcript?.flush() == false {
            lastBannerMessage = "履歴を保存できませんでした。空き容量と保存先を確認してください"
            onChange?()
        }
    }

    public func historyLogURL(id: UUID) -> URL? {
        guard let tab = tabs.first(where: { $0.id == id }) else { return nil }
        return historyStore.logFileURL(for: tab.pane.id)
    }

    // MARK: - 休眠と復帰

    public func hibernateTab(id: UUID, reason: String = "手動休眠") {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        hibernate(tab, reason: reason, idleFor: nil)
    }

    /// 一括操作と自動休眠は、対象を決めた直後に処理が動き出しても終了しないよう再確認する。
    @discardableResult
    private func hibernate(_ tab: TabSession, reason: String, idleFor: TimeInterval?) -> Bool {
        guard tab.state != .hibernated else { return false }
        let now = Date()
        let pane = tab.pane
        let snap = processMonitor.sample(tabs: [pane.query], updateCPU: false)
        guard let metrics = snap.perTab[pane.launchID], !metrics.processes.isEmpty else {
            return keepRunning(tab, "実行中の処理を特定できません")
        }
        let previous = pane.currentAgent
        let command = pane.resumeCommand
        pane.update(metrics, now: now)
        if idleFor != nil {
            guard let previous, pane.currentAgent?.matches(previous) == true,
                  command == pane.resumeCommand else { return false }
        }
        if pane.unresolvedAgent || (pane.agentKind != .none && pane.resumeCommand == nil) ||
            (previous != nil && pane.currentAgent == nil) {
            return keepRunning(tab, "同じ会話に戻れることを確認できません")
        }
        if let idleFor {
            guard let since = tab.safeIdleSince,
                  now.timeIntervalSince(since) >= idleFor else { return false }
        }

        do {
            try saveScreen(pane)
        } catch {
            return keepRunning(tab, "履歴か画面を保存できません")
        }
        guard persistState(hibernating: tab.id) else { return keepRunning(tab, "再開先を保存できません") }
        if idleFor != nil && (pane.transcript?.activity.lastOutput ?? .distantFuture) > now {
            persistState()
            return false
        }
        tab.state = .hibernated
        tab.reopens = false
        tab.overLimitSince = nil
        stop(tab, processes: pane.processes)
        lastBannerMessage = "「\(tab.displayTitle)」を\(reason)しました"
        groups.first { $0.selectedTabID == tab.id }?.onSelectionChange?()
        onChange?()
        return true
    }

    private func keepRunning(_ tab: TabSession, _ detail: String) -> Bool {
        lastBannerMessage = "\(detail)。\(tab.displayTitle) の処理を続けます"
        onChange?()
        return false
    }

    private func saveScreen(_ pane: TerminalPane) throws {
        guard let surface = pane.surface, pane.transcript?.flush() == true else { throw CocoaError(.fileWriteUnknown) }
        try historyStore.saveSnapshot(paneID: pane.id, text: surface.screenText(rows: 100))
    }

    @discardableResult
    public func hibernateAllIdleTabs() -> Int {
        let now = Date()
        let candidates = tabs.filter { now.timeIntervalSince($0.safeIdleSince ?? .distantFuture) >= 6 }
        let count = candidates.filter { hibernate($0, reason: "一括休眠", idleFor: 6) }.count
        if count > 0 { lastBannerMessage = "待機中の \(count) タブを休眠しました" }
        else if candidates.isEmpty { lastBannerMessage = "同じ会話に戻れる待機中の裏タブはありません" }
        onChange?()
        return count
    }

    private func wakeTab(_ tab: TabSession) {
        let pane = tab.pane
        guard Self.isDirectory(pane.workingDirectory) else {
            lastBannerMessage = "元の作業フォルダが見つからないため、休眠を続けます"
            return
        }
        let command = AgentSessionDetector.validatedResumeCommand(pane.resumeCommand, kind: pane.agentKind)
        if pane.agentKind != .none && command == nil {
            lastBannerMessage = "会話を特定できないため、作業フォルダだけを開きました"
        }
        guard spawn(pane, command: command, restoreScreen: true) else { return }
        tab.reopens = true
        tab.overLimitSince = nil
        tab.updateState()
    }

    public func resumeFrozenTab(id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }), !tab.frozen.isEmpty else { return }
        ProcessTreeMonitor.resumeTabProcesses(tab.frozen)
        tab.frozen.removeAll()
        tab.overLimitSince = nil
        tab.pane.receivedInput()
        tab.updateState()
        tab.primarySurface?.inputHeld = false
        lastBannerMessage = "「\(tab.displayTitle)」の一時停止を解除しました"
        onChange?()
    }

    public func jumpToNextWaitingTab(in group: WindowTabs) {
        let tabs = group.tabs
        guard !tabs.isEmpty else { return }
        let index = tabs.firstIndex { $0.id == group.selectedTabID } ?? -1
        for offset in 1...tabs.count {
            let tab = tabs[(index + offset) % tabs.count]
            if tab.state == .waitingInput || tab.state == .frozenByLimit {
                selectTab(id: tab.id)
                return
            }
        }
    }

    public func shutdown() {
        guard !shuttingDown else { return }
        shuttingDown = true
        monitorTimer?.invalidate()
        monitorTimer = nil
        inFlight?.cancel()
        reopening?.cancel()
        let live = tabs.filter { $0.primarySurface != nil }
        let fresh = processMonitor.sample(tabs: live.map(\.pane.query), updateCPU: false)
        for tab in live {
            let pane = tab.pane
            if let metrics = fresh.perTab[pane.launchID], !metrics.processes.isEmpty {
                pane.update(metrics, now: Date())
            }
            try? saveScreen(pane)
        }
        persistState()
        for tab in live {
            stop(tab, processes: fresh.perTab[tab.pane.launchID]?.processes ?? [])
        }
    }

    // MARK: - メモリと待機状態

    private var trackedPanes: [TerminalPane] {
        tabs.map(\.pane).filter { $0.surface != nil || !$0.processes.isEmpty }
    }

    private func scheduleSample() {
        guard !shuttingDown, inFlight == nil else { return }
        let requests = trackedPanes.map { pane in
            PeriodicSampler.Request(id: pane.launchID, ttyPaths: pane.query.ttyPaths,
                                    directory: pane.workingDirectory, terminal: pane.terminalHint,
                                    live: pane.surface != nil)
        }
        let started = Date()
        inFlight = Task(priority: .utility) { [weak self, sampler] in
            let (snap, detections) = await sampler.sample(requests)
            guard let self, !Task.isCancelled else { return }
            self.inFlight = nil
            // 計測中にタブを閉じたり再開した場合は、古い計測で新しい処理を操作しない。
            let current = self.trackedPanes
            guard requests.count == current.count, zip(requests, current).allSatisfy({
                $0.id == $1.launchID && $0.live == ($1.surface != nil)
            }) else {
                self.scheduleSample()
                return
            }
            self.apply(snap, now: started, detections: detections)
        }
    }

    public func sampleAndEnforceNow() {
        guard !shuttingDown else { return }
        let snapshot = processMonitor.sample(tabs: trackedPanes.map(\.query))
        apply(snapshot, now: Date(), detections: [:])
    }

    private func apply(_ snap: ProcessTreeMonitor.Snapshot, now: Date, detections: [UUID: DetectedAgentInfo]) {
        guard !shuttingDown else { return }
        if lastBannerMessage != nil && now >= bannerExpires { lastBannerMessage = nil }
        appFootprintBytes = snap.appFootprintBytes
        systemPressure = snap.systemPressure
        var changed = false
        let limit = UInt64(perTabLimitGB * 1024 * 1024 * 1024)
        for tab in tabs {
            let pane = tab.pane
            let metrics = snap.perTab[pane.launchID] ?? .zero
            tab.footprintBytes = metrics.totalFootprintBytes
            tab.cpuPercent = metrics.cpuPercent
            guard pane.surface != nil else {
                pane.processes = metrics.processes
                continue
            }
            let before = pane.record
            pane.update(metrics, now: now, detection: detections[pane.launchID])
            if before.workingDirectory != pane.workingDirectory || before.resumeCommand != pane.resumeCommand ||
                before.agentKind != pane.agentKind || before.sessionTitle != pane.sessionTitle ||
                before.hasConversation != pane.hasConversation { changed = true }
            if pane.transcript?.activity.writeFailed == true {
                lastBannerMessage = "「\(tab.displayTitle)」の履歴を保存できませんでした"
            }
            let records = tab.latestProcesses
            if !tab.frozen.isEmpty {
                tab.frozen.removeAll { frozen in !records.contains { $0.matches(frozen) && $0.isStopped } }
                pane.surface?.inputHeld = !tab.frozen.isEmpty
            }
            tab.updateState()
            guard tab.frozen.isEmpty else { continue }

            if limit > 0 && tab.footprintBytes > limit {
                if let since = tab.overLimitSince {
                    if now.timeIntervalSince(since) >= 30 {
                        freeze(tab, reason: "30秒間メモリ上限を超えたため")
                    }
                } else {
                    tab.overLimitSince = now
                    lastBannerMessage = "「\(tab.displayTitle)」が上限を超えました。30秒続くと一時停止します"
                }
            } else { tab.overLimitSince = nil }

            if autoHibernateMinutes > 0, let since = tab.safeIdleSince,
               now.timeIntervalSince(since) >= Double(autoHibernateMinutes) * 60 {
                hibernate(tab, reason: "自動休眠", idleFor: Double(autoHibernateMinutes) * 60)
            }
        }
        totalTabsFootprintBytes = tabs.reduce(0) { $0 + $1.footprintBytes }
        if changed { persistState() }
        let highAggregate = snap.physicalMemoryBytes > 0 &&
            totalTabsFootprintBytes + appFootprintBytes > snap.physicalMemoryBytes * 3 / 4
        if systemPressure == .critical || (systemPressure == .warning && highAggregate) {
            relievePressure(now: now)
        }
        onChange?()
    }

    private func freeze(_ tab: TabSession, reason: String) {
        let frozen = ProcessTreeMonitor.freezeTabProcesses(tab.latestProcesses)
        guard !frozen.isEmpty else { return }
        tab.frozen = frozen
        tab.primarySurface?.inputHeld = true
        tab.state = .frozenByLimit
        lastBannerMessage = "\(reason)「\(tab.displayTitle)」を一時停止しました"
    }

    private func relievePressure(now: Date) {
        if autoHibernateMinutes > 0 {
            let candidates = tabs.compactMap { tab -> (TabSession, Date)? in
                guard let since = tab.safeIdleSince, now.timeIntervalSince(since) >= 6 else { return nil }
                return (tab, since)
            }
            if let oldest = candidates.min(by: { $0.1 < $1.1 })?.0,
               hibernate(oldest, reason: "メモリ逼迫のため休眠", idleFor: 6) { return }
        }
        // 一時停止はメモリを返さない。逼迫が続いても全タブを順に止めない。
        guard systemPressure == .critical, perTabLimitGB > 0,
              !tabs.contains(where: { !$0.frozen.isEmpty }) else { return }
        let active = tabs.filter {
            $0.backgroundSince != nil && !$0.isPinned && $0.state == .working && $0.footprintBytes > 512 * 1024 * 1024
        }
        if let heaviest = active.max(by: { $0.footprintBytes < $1.footprintBytes }) {
            freeze(heaviest, reason: "Macのメモリが逼迫したため")
        }
    }

    // MARK: - 端末の起動と終了

    private func spawn(_ pane: TerminalPane, command: String? = nil, restoreScreen: Bool = false) -> Bool {
        guard let app = runtime.app else { return false }
        let launchID = UUID()
        let transcript = historyStore.transcript(for: pane.id)
        var options = SurfaceOptions(
            workingDirectory: pane.workingDirectory,
            environment: ["AI_TERMINAL_TAB_ID": launchID.uuidString],
            initialInput: command.map { $0 + "\n" }
        )
        if restoreScreen { options.initialOutput = historyStore.loadSnapshot(paneID: pane.id) }
        options.onOutput = { bytes in transcript.append(bytes) }
        pane.startedAt = Date()
        pane.beginLaunch(resuming: restoreScreen && command != nil)
        pane.hasPendingInput = false
        pane.receivedInput()
        let surface = SurfaceView(app: app, options: options)
        guard surface.surface != nil else {
            lastBannerMessage = "ターミナルを開けませんでした。タブを選び直してください"
            return false
        }
        pane.launchID = launchID
        pane.currentAgent = nil
        pane.processes = []
        pane.resetActivity()
        pane.transcript = transcript
        pane.surface = surface
        pane.scroller = SurfaceScroller(surface: surface)
        surface.keyInterceptor = { [weak surface] event in
            surface?.handleCodexShortcut(event) ?? false
        }
        surface.onProgramStatus = { [weak pane] status in
            guard let pane, pane.launchID == launchID else { return }
            pane.lastReport = status
            guard status.at >= pane.lastInputAt, status.at >= (pane.status?.at ?? .distantPast) else { return }
            pane.status = status
            if status.state != .idle && status.state != .done { pane.idleSince = nil }
        }
        surface.onUserInput = { [weak pane] in
            guard let pane, pane.launchID == launchID else { return }
            pane.hasPendingInput = true
            pane.receivedInput()
        }
        surface.onReturnKey = { [weak pane] in
            guard let pane, pane.launchID == launchID else { return }
            pane.hasPendingInput = false
            pane.lastSubmitAt = pane.lastInputAt
        }
        surface.onInterruptKey = { [weak pane] escape in
            guard let pane, pane.launchID == launchID, !escape else { return }
            pane.hasPendingInput = false
        }
        return true
    }

    private func stop(_ tab: TabSession, processes: [ProcessRecord]) {
        let pane = tab.pane
        let frozen = tab.frozen
        tab.frozen.removeAll()
        // 停止中の処理には先に終了を伝え、その通知を受け取るためにだけ停止を解除する。
        ProcessTreeMonitor.terminateAll(processes.map { process in frozen.first { $0.matches(process) } ?? process })
        let view = pane.surface
        pane.surface = nil
        pane.scroller = nil
        view?.close()
        pane.transcript?.flush()
        pane.transcript = nil
        pane.processes = processes
        pane.currentAgent = nil
        pane.status = nil
        pane.resetActivity()
        pane.hasWork = false
        pane.idleSince = nil
    }

    private func handleSurfaceClosed(_ view: SurfaceView) {
        guard !shuttingDown, let tab = tabs.first(where: { $0.primarySurface === view }) else { return }
        closeTab(id: tab.id)
    }

    @discardableResult
    public func persistState(hibernating: UUID? = nil) -> Bool {
        guard !restoring else { return false }
        let records = tabs.map { tab in
            PersistedTabRecord(
                id: tab.id,
                customTitle: tab.customTitle,
                lastDisplayTitle: tab.displayTitle,
                workingDirectory: tab.workingDirectory,
                isPinned: tab.isPinned,
                isHibernated: tab.state == .hibernated || tab.id == hibernating,
                reopens: tab.reopens && tab.id != hibernating,
                agentKind: tab.agentKind,
                resumeCommand: nil,
                primary: tab.pane.record
            )
        }
        do {
            try historyStore.saveState(PersistedAppState(
                autoHibernateMinutes: autoHibernateMinutes,
                autoHibernateEnabled: autoHibernateMinutes > 0,
                perTabLimitGB: perTabLimitGB,
                selectedTabID: activeGroup.selectedTabID,
                tabs: records
            ))
            return true
        } catch {
            lastBannerMessage = "タブと再開先を保存できませんでした"
            return false
        }
    }

    static func defaultStartingDirectory() -> String {
        let gitRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("git").path
        return isDirectory(gitRoot) ? gitRoot : LmuxConfig.workingDirectory()
    }

    private static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }
}
