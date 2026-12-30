import AppKit
import Foundation
import TerminalEngine

@MainActor
public final class SidebarView: NSView {
    public weak var manager: SessionManager?
    private let group: WindowTabs

    private let headerView = NSView()
    private let headerLabel = NSTextField(labelWithString: "AI セッション")
    private let addButton = NSButton()
    private let scrollView = NSScrollView()
    private let stackContainer = FlippedView()
    private var rowViews: [SidebarRowView] = []

    public var onRequestRename: ((UUID) -> Void)?
    public var onRequestOpenLog: ((UUID) -> Void)?
    var onRequestDetach: ((UUID) -> Void)?

    public override var isFlipped: Bool { true }

    public init(manager: SessionManager, group: WindowTabs) {
        self.manager = manager
        self.group = group
        super.init(frame: .zero)
        wantsLayer = true
        setupViews()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func setupViews() {
        headerView.wantsLayer = true
        addSubview(headerView)

        headerLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        headerLabel.textColor = .secondaryLabelColor
        headerView.addSubview(headerLabel)

        addButton.title = "＋ 新規タブ"
        addButton.toolTip = "このウィンドウにタブを開く（⌘T）"
        addButton.bezelStyle = .inline
        addButton.font = .systemFont(ofSize: 11, weight: .medium)
        addButton.target = self
        addButton.action = #selector(handleNewTab)
        headerView.addSubview(addButton)

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = stackContainer
        addSubview(scrollView)
    }

    public override func layout() {
        super.layout()
        updateColors()

        let headerH: CGFloat = 34
        headerView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: headerH)
        headerLabel.frame = NSRect(x: 12, y: 9, width: 120, height: 16)
        addButton.frame = NSRect(x: bounds.width - 88, y: 6, width: 78, height: 22)

        scrollView.frame = NSRect(x: 0, y: headerH, width: bounds.width, height: max(0, bounds.height - headerH))
        layoutRows()
    }

    private func updateColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = (isDark ? NSColor(srgbRed: 0.14, green: 0.16, blue: 0.20, alpha: 1)
                                         : NSColor(srgbRed: 0.93, green: 0.95, blue: 0.97, alpha: 1)).cgColor
    }

    public func reload() {
        guard let manager else { return }
        let tabs = group.tabs

        while rowViews.count < tabs.count {
            let row = SidebarRowView()
            row.onSelect = { [weak self] id in self?.manager?.selectTab(id: id) }
            row.onClose = { [weak self] id in self?.manager?.closeTab(id: id) }
            row.addCloseUnstartedTabsItem = { [weak self] in self?.addCloseUnstartedTabsItem(to: $0) }
            row.onTogglePin = { [weak self] id in self?.manager?.togglePin(id: id) }
            row.onHibernate = { [weak self] id in self?.manager?.hibernateTab(id: id, reason: "手動休眠") }
            row.onResumeFrozen = { [weak self] id in self?.manager?.resumeFrozenTab(id: id) }
            row.onRename = { [weak self] id in self?.onRequestRename?(id) }
            row.onOpenLog = { [weak self] id in self?.onRequestOpenLog?(id) }
            stackContainer.addSubview(row)
            rowViews.append(row)
        }
        while rowViews.count > tabs.count {
            let removed = rowViews.removeLast()
            removed.removeFromSuperview()
        }

        let limitBytes: UInt64 = manager.perTabLimitGB > 0
            ? UInt64(manager.perTabLimitGB * 1024.0 * 1024.0 * 1024.0) : 0

        for (index, tab) in tabs.enumerated() {
            let row = rowViews[index]
            row.onDetach = tabs.count > 1 ? onRequestDetach : nil
            row.configure(
                tab: tab,
                index: index,
                isSelected: tab.id == group.selectedTabID,
                limitBytes: limitBytes
            )
        }
        layoutRows()
    }

    private func layoutRows() {
        let rowH: CGFloat = 32
        let padX: CGFloat = 8
        let gap: CGFloat = 2
        let w = max(0, scrollView.contentSize.width - padX * 2)
        var y: CGFloat = 4
        for row in rowViews {
            row.frame = NSRect(x: padX, y: y, width: w, height: rowH)
            row.needsLayout = true
            row.needsDisplay = true
            y += rowH + gap
        }
        stackContainer.frame = NSRect(x: 0, y: 0, width: scrollView.contentSize.width,
                                      height: max(y + 8, scrollView.contentSize.height))
    }

    @objc private func handleNewTab() {
        _ = manager?.createTab(in: group)
    }

    func addCloseUnstartedTabsItem(to menu: NSMenu) {
        let item = menu.addItem(withTitle: "対話を始めていないタブをすべて閉じる",
                                action: #selector(closeUnstartedTabs), keyEquivalent: "")
        item.target = self
        item.toolTip = "すべてのウィンドウで、対話前のタブを閉じて履歴を削除します"
    }

    @objc private func closeUnstartedTabs() {
        manager?.closeUnstartedTabs()
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// AI が動いている間だけ回る印。止まっているタブと動きで見分ける。
private final class RunningIndicator: NSView {
    private let arc = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let box = CGRect(x: 0, y: 0, width: 16, height: 16)
        let color = NSColor(srgbRed: 0.16, green: 0.70, blue: 0.38, alpha: 1).cgColor
        let track = CAShapeLayer()
        for ring in [track, arc] {
            ring.frame = box
            ring.path = CGPath(ellipseIn: box.insetBy(dx: 2, dy: 2), transform: nil)
            ring.fillColor = nil
            ring.strokeColor = color
            ring.lineWidth = 2.5
            layer?.addSublayer(ring)
        }
        track.opacity = 0.25
        arc.strokeEnd = 0.35
        arc.lineCap = .round
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.byValue = -2 * Double.pi
        turn.duration = 1
        turn.repeatCount = .infinity
        // 画面を隠して戻したときも回り続けるようにする。
        turn.isRemovedOnCompletion = false
        arc.add(turn, forKey: "turn")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }
}

@MainActor
private final class SidebarRowView: NSView {
    var tabID: UUID?
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var addCloseUnstartedTabsItem: ((NSMenu) -> Void)?
    var onTogglePin: ((UUID) -> Void)?
    var onHibernate: ((UUID) -> Void)?
    var onResumeFrozen: ((UUID) -> Void)?
    var onRename: ((UUID) -> Void)?
    var onOpenLog: ((UUID) -> Void)?
    var onDetach: ((UUID) -> Void)?

    private var isSelectedRow = false
    private var isHovered = false
    private var currentState: TabRunState = .shell
    private var isPinned = false

    private let stateIcon = NSImageView()
    private let runningIndicator = RunningIndicator()
    private let titleLabel = NSTextField(labelWithString: "")
    private let memoryLabel = NSTextField(labelWithString: "")
    private let shortcutLabel = NSTextField(labelWithString: "")
    private let pinButton = NSButton()
    private let closeButton = NSButton()

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8

        addSubview(stateIcon)
        addSubview(runningIndicator)

        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.usesSingleLineMode = true
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        memoryLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        memoryLabel.usesSingleLineMode = true
        memoryLabel.alignment = .right
        addSubview(memoryLabel)

        shortcutLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        shortcutLabel.alignment = .center
        shortcutLabel.textColor = .secondaryLabelColor
        addSubview(shortcutLabel)

        pinButton.isBordered = false
        pinButton.imagePosition = .imageOnly
        pinButton.target = self
        pinButton.action = #selector(pinClicked)
        addSubview(pinButton)

        closeButton.title = "×"
        closeButton.isBordered = false
        closeButton.font = .systemFont(ofSize: 14, weight: .medium)
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.toolTip = "タブを閉じる（関連プロセスも一括終了）"
        addSubview(closeButton)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func configure(tab: TabSession, index: Int, isSelected: Bool, limitBytes: UInt64) {
        self.tabID = tab.id
        self.isSelectedRow = isSelected
        self.currentState = tab.state
        self.isPinned = tab.isPinned

        titleLabel.stringValue = tab.displayTitle
        shortcutLabel.stringValue = index < 9 ? "⌘\(index + 1)" : ""
        let details = [tab.agentKind.rawValue, tab.state.label, tab.isPinned ? "ピン留め中" : "", shortcutLabel.stringValue]
        titleLabel.toolTip = tab.displayTitle + "\n" + details.filter { !$0.isEmpty }.joined(separator: " ・ ")
        memoryLabel.stringValue = MemoryFormatter.format(tab.footprintBytes)

        let symbol: String
        switch tab.state {
        case .working:
            symbol = "play.circle.fill"
            stateIcon.contentTintColor = NSColor(srgbRed: 0.25, green: 0.72, blue: 0.45, alpha: 1)
        case .waitingInput:
            symbol = "keyboard.fill"
            stateIcon.contentTintColor = .secondaryLabelColor
        case .hibernated:
            symbol = "moon.fill"
            stateIcon.contentTintColor = .tertiaryLabelColor
        case .frozenByLimit:
            symbol = "pause.circle.fill"
            stateIcon.contentTintColor = NSColor(srgbRed: 0.92, green: 0.30, blue: 0.32, alpha: 1)
        case .shell:
            symbol = "terminal"
            stateIcon.contentTintColor = NSColor(srgbRed: 0.45, green: 0.62, blue: 0.85, alpha: 1)
        }
        stateIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tab.state.label)
        stateIcon.toolTip = tab.state.label
        stateIcon.isHidden = tab.isAgentRunning
        runningIndicator.isHidden = !tab.isAgentRunning
        runningIndicator.toolTip = tab.state.label

        // Memory label color coding
        if tab.state == .hibernated {
            memoryLabel.textColor = .tertiaryLabelColor
        } else if limitBytes > 0 && tab.footprintBytes >= limitBytes {
            memoryLabel.textColor = NSColor(srgbRed: 0.92, green: 0.30, blue: 0.32, alpha: 1)
        } else if limitBytes > 0 && Double(tab.footprintBytes) >= Double(limitBytes) * 0.65 {
            memoryLabel.textColor = NSColor(srgbRed: 0.92, green: 0.62, blue: 0.15, alpha: 1)
        } else {
            memoryLabel.textColor = .secondaryLabelColor
        }

        titleLabel.textColor = tab.state == .hibernated ? .secondaryLabelColor : .labelColor
        let pinAction = isPinned ? "ピン留めを解除（自動休眠を許可）" : "ピン留め（自動休眠の対象外にする）"
        pinButton.image = NSImage(systemSymbolName: isPinned ? "pin.fill" : "pin", accessibilityDescription: pinAction)
        pinButton.toolTip = pinAction
        pinButton.contentTintColor = isPinned ? .controlAccentColor : .secondaryLabelColor
        updateActions()
        updateBackground()
    }

    private func updateActions() {
        pinButton.isHidden = !isHovered && !isPinned
        closeButton.isHidden = !isHovered && !isSelectedRow
        shortcutLabel.isHidden = !pinButton.isHidden || !closeButton.isHidden
    }

    private func updateBackground() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if isSelectedRow {
            layer?.backgroundColor = (isDark
                ? NSColor(srgbRed: 0.24, green: 0.28, blue: 0.36, alpha: 1)
                : NSColor(srgbRed: 0.82, green: 0.87, blue: 0.94, alpha: 1)).cgColor
        } else if isHovered {
            layer?.backgroundColor = (isDark
                ? NSColor(srgbRed: 0.19, green: 0.22, blue: 0.28, alpha: 1)
                : NSColor(srgbRed: 0.88, green: 0.91, blue: 0.95, alpha: 1)).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }

    override func layout() {
        super.layout()
        updateBackground()
        let midY = bounds.midY
        stateIcon.frame = NSRect(x: 6, y: midY - 8, width: 16, height: 16)
        runningIndicator.frame = stateIcon.frame

        // 操作欄を固定し、ポインタを合わせてもタイトルと使用量が動かないようにする。
        let actionsX = bounds.width - 44
        pinButton.frame = NSRect(x: actionsX, y: midY - 10, width: 20, height: 20)
        closeButton.frame = NSRect(x: actionsX + 20, y: midY - 10, width: 20, height: 20)
        shortcutLabel.frame = NSRect(x: actionsX, y: midY - 7, width: 40, height: 15)

        let memoryWidth = max(52, ceil(memoryLabel.intrinsicContentSize.width))
        memoryLabel.frame = NSRect(x: actionsX - memoryWidth - 2, y: midY - 7, width: memoryWidth, height: 15)
        titleLabel.frame = NSRect(x: 25, y: midY - 8, width: max(0, memoryLabel.frame.minX - 28), height: 17)
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach { removeTrackingArea($0) }
        super.updateTrackingAreas()
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateActions()
        updateBackground()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateActions()
        updateBackground()
    }

    override func mouseDown(with event: NSEvent) {
        if let id = tabID { onSelect?(id) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard tabID != nil else { return nil }
        let menu = NSMenu()
        if currentState == .hibernated {
            menu.addItem(withTitle: "休眠中のタブを再開", action: #selector(wakeClicked), keyEquivalent: "").target = self
        } else {
            if currentState == .frozenByLimit {
                menu.addItem(withTitle: "一時停止を解除", action: #selector(resumeFrozenClicked), keyEquivalent: "").target = self
            }
            menu.addItem(withTitle: "処理を終了して休眠", action: #selector(hibernateClicked), keyEquivalent: "").target = self
        }

        let pinTitle = isPinned ? "ピン留めを解除（自動休眠を許可）" : "ピン留め（自動休眠しない）"
        menu.addItem(withTitle: pinTitle, action: #selector(pinClicked), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "保存した履歴を開く", action: #selector(openLogClicked), keyEquivalent: "").target = self
        menu.addItem(withTitle: "タブ名を変更…", action: #selector(renameClicked), keyEquivalent: "").target = self
        if onDetach != nil {
            menu.addItem(withTitle: "新しいウィンドウに移動", action: #selector(detachClicked), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "タブを閉じる（関連プロセス一括終了）", action: #selector(closeClicked), keyEquivalent: "").target = self
        addCloseUnstartedTabsItem?(menu)
        return menu
    }

    @objc private func pinClicked() {
        if let id = tabID { onTogglePin?(id) }
    }

    @objc private func closeClicked() {
        if let id = tabID { onClose?(id) }
    }

    @objc private func wakeClicked() {
        if let id = tabID { onSelect?(id) }
    }

    @objc private func resumeFrozenClicked() {
        if let id = tabID { onResumeFrozen?(id) }
    }

    @objc private func hibernateClicked() {
        if let id = tabID { onHibernate?(id) }
    }

    @objc private func renameClicked() {
        if let id = tabID { onRename?(id) }
    }

    @objc private func detachClicked() {
        if let id = tabID { onDetach?(id) }
    }

    @objc private func openLogClicked() {
        if let id = tabID { onOpenLog?(id) }
    }
}
