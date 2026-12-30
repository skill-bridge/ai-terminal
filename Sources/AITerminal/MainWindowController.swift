import AppKit
import Foundation
import TerminalEngine

@MainActor
public final class MainWindowController: NSObject, NSWindowDelegate {
    public let manager: SessionManager
    public let group: WindowTabs
    public let window: NSWindow
    public let headless: Bool
    var onNewWindow: (() -> Void)?
    var onDetachTab: ((UUID) -> Void)?
    var onClose: ((MainWindowController) -> Void)?
    private let mainMenu = NSMenu()

    private let rootView = FlippedContainerView()
    private let topBarView = NSView()
    private let pressureDot = NSView()
    private let summaryLabel = NSTextField(labelWithString: "")
    private let noticeLabel = NSTextField(labelWithString: "")
    private let hibernateIdleButton = NSButton()
    private let hibernatePopup = NSPopUpButton()
    private let limitPopup = NSPopUpButton()

    private let sidebarView: SidebarView
    private let dividerView = NSView()
    private let terminalContainer = NSView()

    public init(manager: SessionManager, group: WindowTabs, headless: Bool = false) {
        self.manager = manager
        self.group = group
        self.headless = headless
        self.sidebarView = SidebarView(manager: manager, group: group)

        let rect = NSRect(x: 120, y: 120, width: 1320, height: 840)
        let style: NSWindow.StyleMask = headless
            ? [.borderless]
            : [.titled, .closable, .miniaturizable, .resizable]
        self.window = NSWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
        super.init()

        window.title = "AI Terminal"
        window.minSize = NSSize(width: 820, height: 480)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.contentView = rootView
        if headless {
            window.setFrameOrigin(NSPoint(x: -16000, y: -16000))
        } else {
            window.center()
        }

        setupLayout()
        layoutRoot()
        wireCallbacks()
        buildMainMenu()
    }

    public func show() {
        refreshStatusAndSidebar()
        rebuildTerminalArea()
        if !headless {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            synchronizeSurfaces()
        }
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        manager.activate(group)
        NSApp.mainMenu = mainMenu
        synchronizeSurfaces()
    }
    public func windowDidResignKey(_ notification: Notification) { synchronizeSurfaces() }
    public func windowDidChangeOcclusionState(_ notification: Notification) { synchronizeSurfaces() }
    public func windowDidMiniaturize(_ notification: Notification) { synchronizeSurfaces() }
    public func windowDidDeminiaturize(_ notification: Notification) { synchronizeSurfaces() }

    public func windowWillClose(_ notification: Notification) {
        synchronizeSurfaces(closing: true)
        onClose?(self)
    }

    private func synchronizeSurfaces(closing: Bool = false) {
        guard let surface = group.selectedTab?.primarySurface else { return }
        let visible = !closing && (headless || (window.isVisible && !window.isMiniaturized &&
                                               window.occlusionState.contains(.visible)))
        if closing || surface.occlusionVisible != visible {
            surface.setOcclusion(visible: visible, inWindow: !closing && !visible)
        }
        let hasInput = headless || window.firstResponder === surface
        surface.focusDidChange(visible && surface.windowIsKey && hasInput)
    }

    private func setupLayout() {
        topBarView.wantsLayer = true
        rootView.addSubview(topBarView)

        pressureDot.wantsLayer = true
        pressureDot.layer?.cornerRadius = 5
        topBarView.addSubview(pressureDot)

        summaryLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        topBarView.addSubview(summaryLabel)

        noticeLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        noticeLabel.textColor = .secondaryLabelColor
        noticeLabel.lineBreakMode = .byTruncatingTail
        topBarView.addSubview(noticeLabel)

        hibernateIdleButton.title = "待機タブを一括休眠"
        hibernateIdleButton.bezelStyle = .rounded
        hibernateIdleButton.controlSize = .small
        hibernateIdleButton.font = .systemFont(ofSize: 11, weight: .medium)
        hibernateIdleButton.target = self
        hibernateIdleButton.action = #selector(hibernateAllIdleAction)
        topBarView.addSubview(hibernateIdleButton)

        hibernatePopup.controlSize = .small
        hibernatePopup.font = .systemFont(ofSize: 11)
        hibernatePopup.addItems(withTitles: ["休眠: 5分", "休眠: 15分", "休眠: 30分", "休眠: オフ"])
        hibernatePopup.target = self
        hibernatePopup.action = #selector(hibernateIntervalChanged)
        topBarView.addSubview(hibernatePopup)

        limitPopup.controlSize = .small
        limitPopup.font = .systemFont(ofSize: 11)
        limitPopup.addItems(withTitles: ["上限: 2GB", "上限: 4GB", "上限: 6GB", "上限: 8GB", "上限: 無制限"])
        limitPopup.target = self
        limitPopup.action = #selector(perTabLimitChanged)
        topBarView.addSubview(limitPopup)

        rootView.addSubview(sidebarView)

        dividerView.wantsLayer = true
        rootView.addSubview(dividerView)

        terminalContainer.wantsLayer = true
        rootView.addSubview(terminalContainer)

        rootView.onLayout = { [weak self] in
            self?.layoutRoot()
        }
    }

    private func wireCallbacks() {
        group.onEmpty = { [weak self] in self?.window.close() }
        group.onSelectionChange = { [weak self] in
            self?.rebuildTerminalArea()
        }
        sidebarView.onRequestRename = { [weak self] id in
            self?.promptRenameTab(id: id)
        }
        sidebarView.onRequestOpenLog = { [weak self] id in
            self?.openHistoryLog(id: id)
        }
        sidebarView.onRequestDetach = { [weak self] id in
            self?.onDetachTab?(id)
        }
    }

    private func layoutRoot() {
        let b = rootView.bounds
        let topH: CGFloat = b.width < 1200 ? 58 : 38
        let sideW: CGFloat = 248

        let isDark = rootView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        topBarView.layer?.backgroundColor = (isDark
            ? NSColor(srgbRed: 0.12, green: 0.14, blue: 0.17, alpha: 1)
            : NSColor(srgbRed: 0.90, green: 0.92, blue: 0.95, alpha: 1)).cgColor
        dividerView.layer?.backgroundColor = (isDark
            ? NSColor(white: 1.0, alpha: 0.08)
            : NSColor(white: 0.0, alpha: 0.12)).cgColor
        terminalContainer.layer?.backgroundColor = (manager.runtime.background ?? Nord.darkBackground).cgColor

        topBarView.frame = NSRect(x: 0, y: 0, width: b.width, height: topH)
        sidebarView.frame = NSRect(x: 0, y: topH, width: sideW, height: max(0, b.height - topH))
        dividerView.frame = NSRect(x: sideW, y: topH, width: 1, height: max(0, b.height - topH))
        terminalContainer.frame = NSRect(x: sideW + 1, y: topH,
                                         width: max(0, b.width - sideW - 1),
                                         height: max(0, b.height - topH))

        // Top bar widgets
        pressureDot.frame = NSRect(x: 14, y: 14, width: 10, height: 10)
        summaryLabel.frame = NSRect(x: 30, y: 10, width: 350, height: 18)

        let rightLimitX = b.width - 116
        limitPopup.frame = NSRect(x: rightLimitX, y: 7, width: 106, height: 24)
        let hibPopupX = rightLimitX - 108
        hibernatePopup.frame = NSRect(x: hibPopupX, y: 7, width: 102, height: 24)
        let hibBtnX = hibPopupX - 142
        hibernateIdleButton.frame = NSRect(x: hibBtnX, y: 7, width: 136, height: 24)

        if b.width < 1200 {
            for control in [pressureDot, summaryLabel, limitPopup, hibernatePopup, hibernateIdleButton] {
                control.frame.origin.y += 20
            }
            noticeLabel.frame = NSRect(x: 30, y: 3, width: b.width - 44, height: 18)
        } else {
            noticeLabel.frame = NSRect(x: 386, y: 10, width: max(0, hibBtnX - 398), height: 18)
        }

        // Resize terminal subviews
        for sub in terminalContainer.subviews {
            sub.frame = terminalContainer.bounds
        }
    }

    func refreshStatusAndSidebar() {
        let p = manager.systemPressure
        let pColor: NSColor
        switch p {
        case .normal: pColor = NSColor(srgbRed: 0.25, green: 0.75, blue: 0.45, alpha: 1)
        case .warning: pColor = NSColor(srgbRed: 0.95, green: 0.68, blue: 0.18, alpha: 1)
        case .critical: pColor = NSColor(srgbRed: 0.92, green: 0.30, blue: 0.32, alpha: 1)
        }
        pressureDot.layer?.backgroundColor = pColor.cgColor

        let appMem = MemoryFormatter.format(manager.appFootprintBytes)
        let tabsMem = MemoryFormatter.format(manager.totalTabsFootprintBytes)
        summaryLabel.stringValue = "\(p.label) ｜ 本体 \(appMem) ｜ 全タブ \(tabsMem)"
        noticeLabel.stringValue = manager.lastBannerMessage ?? ""
        noticeLabel.toolTip = manager.lastBannerMessage
        let frozen = group.selectedTab?.state == .frozenByLimit
        hibernateIdleButton.title = frozen ? "一時停止を解除" : "待機タブを一括休眠"
        hibernateIdleButton.action = frozen ? #selector(resumeCurrentTabAction) : #selector(hibernateAllIdleAction)

        syncPopups()
        sidebarView.reload()

        if let sel = group.selectedTab {
            window.title = "AI Terminal — \(sel.displayTitle) (\(MemoryFormatter.format(sel.footprintBytes)))"
        }
    }

    private func syncPopups() {
        switch manager.autoHibernateMinutes {
        case 5: hibernatePopup.selectItem(at: 0)
        case 15: hibernatePopup.selectItem(at: 1)
        case 30: hibernatePopup.selectItem(at: 2)
        default: hibernatePopup.selectItem(at: 3)
        }
        let presets = [2.0, 4.0, 6.0, 8.0, 0.0]
        if let index = presets.firstIndex(of: manager.perTabLimitGB) {
            if limitPopup.numberOfItems > presets.count { limitPopup.removeItem(at: presets.count) }
            limitPopup.selectItem(at: index)
        } else {
            let bytes = UInt64(manager.perTabLimitGB * 1024 * 1024 * 1024)
            if limitPopup.numberOfItems == presets.count {
                limitPopup.addItem(withTitle: "上限: " + MemoryFormatter.format(bytes))
            }
            limitPopup.selectItem(at: presets.count)
        }
    }

    private func rebuildTerminalArea() {
        if let surface = group.selectedTab?.primarySurface, surface.window === window {
            if !headless, window.firstResponder !== surface { window.makeFirstResponder(surface) }
            synchronizeSurfaces()
            return
        }

        terminalContainer.subviews.forEach { $0.removeFromSuperview() }

        guard let tab = group.selectedTab else { return }
        guard let surface = tab.primarySurface else {
            let holder = NSView(frame: terminalContainer.bounds)
            holder.autoresizingMask = [.width, .height]
            let wake = NSButton(title: "休眠中のタブを再開", target: self, action: #selector(resumeCurrentTabAction))
            wake.bezelStyle = .rounded
            wake.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(wake)
            NSLayoutConstraint.activate([
                wake.centerXAnchor.constraint(equalTo: holder.centerXAnchor),
                wake.centerYAnchor.constraint(equalTo: holder.centerYAnchor)
            ])
            terminalContainer.addSubview(holder)
            return
        }

        surface.frame = terminalContainer.bounds
        terminalContainer.addSubview(surface)
        if let scroller = tab.primaryScroller {
            scroller.frame = terminalContainer.bounds
            terminalContainer.addSubview(scroller)
        }
        if !headless { window.makeFirstResponder(surface) }
        synchronizeSurfaces()
    }

    // MARK: - Window & Menu Actions

    @objc private func resumeCurrentTabAction() {
        guard let tab = group.selectedTab else { return }
        if tab.state == .frozenByLimit { manager.resumeFrozenTab(id: tab.id) }
        else if tab.state == .hibernated { manager.selectTab(id: tab.id) }
    }

    @objc public func newTabAction() {
        _ = manager.createTab(in: group)
        if !headless && !window.isKeyWindow {
            NSApp.activate(ignoringOtherApps: true)
            show()
        }
    }

    @objc func newWindowAction() { onNewWindow?() }

    @objc private func closeWindowAction() { window.performClose(nil) }

    @objc public func closeCurrentTabAction() {
        guard let tab = group.selectedTab else { return }
        manager.closeTab(id: tab.id)
    }

    @objc public func hibernateAllIdleAction() {
        _ = manager.hibernateAllIdleTabs()
    }

    @objc public func hibernateCurrentTabAction() {
        guard let tab = group.selectedTab else { return }
        manager.hibernateTab(id: tab.id, reason: "手動休眠")
    }

    @objc public func togglePinCurrentTabAction() {
        guard let tab = group.selectedTab else { return }
        manager.togglePin(id: tab.id)
    }

    @objc public func jumpNextWaitingAction() {
        manager.jumpToNextWaitingTab(in: group)
    }

    @objc public func openCurrentLogAction() {
        guard let tab = group.selectedTab else { return }
        openHistoryLog(id: tab.id)
    }

    @objc public func selectPreviousTabAction() {
        let tabs = group.tabs
        guard tabs.count > 1, let cur = group.selectedTabID,
              let idx = tabs.firstIndex(where: { $0.id == cur }) else { return }
        let prev = (idx - 1 + tabs.count) % tabs.count
        manager.selectTab(id: tabs[prev].id)
    }

    @objc public func selectNextTabAction() {
        let tabs = group.tabs
        guard tabs.count > 1, let cur = group.selectedTabID,
              let idx = tabs.firstIndex(where: { $0.id == cur }) else { return }
        let next = (idx + 1) % tabs.count
        manager.selectTab(id: tabs[next].id)
    }

    @objc public func selectTabByNumberAction(_ sender: NSMenuItem) {
        let index = sender.tag
        guard index >= 0, index < group.tabs.count else { return }
        manager.selectTab(id: group.tabs[index].id)
    }

    @objc private func hibernateIntervalChanged() {
        switch hibernatePopup.indexOfSelectedItem {
        case 0: manager.autoHibernateMinutes = 5
        case 1: manager.autoHibernateMinutes = 15
        case 2: manager.autoHibernateMinutes = 30
        default: manager.autoHibernateMinutes = 0
        }
    }

    @objc private func perTabLimitChanged() {
        switch limitPopup.indexOfSelectedItem {
        case 0: manager.perTabLimitGB = 2.0
        case 1: manager.perTabLimitGB = 4.0
        case 2: manager.perTabLimitGB = 6.0
        case 3: manager.perTabLimitGB = 8.0
        case 4: manager.perTabLimitGB = 0.0
        default: break
        }
    }

    private func promptRenameTab(id: UUID) {
        guard !headless, let tab = group.tabs.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "タブ名を変更"
        alert.informativeText = "サイドバーに表示する作業名を入力してください（空欄で自動名に戻ります）。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "キャンセル")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        input.stringValue = tab.customTitle ?? tab.displayTitle
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        if alert.runModal() == .alertFirstButtonReturn {
            manager.renameTab(id: id, newTitle: input.stringValue)
        }
    }

    private func openHistoryLog(id: UUID) {
        manager.flushHistory(id: id)
        guard !headless else { return }
        guard let url = manager.historyLogURL(id: id), FileManager.default.fileExists(atPath: url.path) else {
            noticeLabel.stringValue = "保存済みのログはまだありません"
            return
        }
        if !NSWorkspace.shared.open(url) {
            noticeLabel.stringValue = "ログを開けませんでした"
        }
    }

    // MARK: - Main Menu Construction

    private func buildMainMenu() {

        // App Menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "AI Terminal について", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "AI Terminal を隠す", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "AI Terminal を終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // Session Menu
        let sessionItem = NSMenuItem()
        let sessionMenu = NSMenu(title: "セッション")
        let newTab = NSMenuItem(title: "新規タブ", action: #selector(newTabAction), keyEquivalent: "t")
        newTab.target = self
        sessionMenu.addItem(newTab)
        sessionMenu.addItem(withTitle: "新規ウィンドウ", action: #selector(newWindowAction), keyEquivalent: "n").target = self

        sessionMenu.addItem(.separator())

        let hibCur = NSMenuItem(title: "現在のタブの処理を終了して休眠", action: #selector(hibernateCurrentTabAction), keyEquivalent: "M")
        hibCur.keyEquivalentModifierMask = [.command, .shift]
        hibCur.target = self
        sessionMenu.addItem(hibCur)

        let hibAll = NSMenuItem(title: "待機タブを一括休眠", action: #selector(hibernateAllIdleAction), keyEquivalent: "H")
        hibAll.keyEquivalentModifierMask = [.command, .shift]
        hibAll.target = self
        sessionMenu.addItem(hibAll)

        let pin = NSMenuItem(title: "常時稼働（ピン留め）切替", action: #selector(togglePinCurrentTabAction), keyEquivalent: "P")
        pin.keyEquivalentModifierMask = [.command, .shift]
        pin.target = self
        sessionMenu.addItem(pin)

        let jump = NSMenuItem(title: "入力待ちの次のタブへ移動", action: #selector(jumpNextWaitingAction), keyEquivalent: "J")
        jump.keyEquivalentModifierMask = [.command, .shift]
        jump.target = self
        sessionMenu.addItem(jump)

        let openLog = NSMenuItem(title: "保存した履歴を開く", action: #selector(openCurrentLogAction), keyEquivalent: "L")
        openLog.keyEquivalentModifierMask = [.command, .shift]
        openLog.target = self
        sessionMenu.addItem(openLog)

        sessionMenu.addItem(.separator())
        let close = NSMenuItem(title: "タブを閉じる", action: #selector(closeCurrentTabAction), keyEquivalent: "w")
        close.target = self
        sessionMenu.addItem(close)
        sidebarView.addCloseUnstartedTabsItem(to: sessionMenu)
        let closeWindow = sessionMenu.addItem(withTitle: "ウィンドウを閉じる", action: #selector(closeWindowAction), keyEquivalent: "W")
        closeWindow.keyEquivalentModifierMask = [.command, .shift]
        closeWindow.target = self

        sessionItem.submenu = sessionMenu
        mainMenu.addItem(sessionItem)

        // Edit Menu
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "編集")
        editMenu.addItem(withTitle: "コピー", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "ペースト", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "すべてを選択", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // Window / Tab Navigation Menu
        let winItem = NSMenuItem()
        let winMenu = NSMenu(title: "ウィンドウ")
        let prevTab = NSMenuItem(title: "前のタブ", action: #selector(selectPreviousTabAction), keyEquivalent: "[")
        prevTab.keyEquivalentModifierMask = [.command, .shift]
        prevTab.target = self
        winMenu.addItem(prevTab)

        let nextTab = NSMenuItem(title: "次のタブ", action: #selector(selectNextTabAction), keyEquivalent: "]")
        nextTab.keyEquivalentModifierMask = [.command, .shift]
        nextTab.target = self
        winMenu.addItem(nextTab)

        winMenu.addItem(.separator())
        for idx in 0..<9 {
            let item = NSMenuItem(title: "タブ \(idx + 1)", action: #selector(selectTabByNumberAction(_:)), keyEquivalent: "\(idx + 1)")
            item.tag = idx
            item.target = self
            winMenu.addItem(item)
        }
        winItem.submenu = winMenu
        mainMenu.addItem(winItem)

        rootView.shortcutMenus = [sessionMenu, winMenu]
        if NSApp.mainMenu == nil { NSApp.mainMenu = mainMenu }
    }

    public func snapshotPNG(to url: URL) throws {
        rootView.layoutSubtreeIfNeeded()
        guard let rep = rootView.bitmapImageRepForCachingDisplay(in: rootView.bounds) else { return }
        rootView.cacheDisplay(in: rootView.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try data.write(to: url, options: .atomic)
        }
    }
}

private final class FlippedContainerView: NSView {
    var onLayout: (() -> Void)?
    var shortcutMenus: [NSMenu] = []
    override var isFlipped: Bool { true }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Only app commands take precedence over Ghostty. Leave editing and IME events to the pane.
        if event.type == .keyDown, event.modifierFlags.contains(.command),
           shortcutMenus.contains(where: { $0.performKeyEquivalent(with: event) }) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func layout() {
        super.layout()
        onLayout?()
    }
}
