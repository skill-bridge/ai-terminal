import AppKit
import Carbon
import TerminalEngine

private enum CodexShortcut {
    case selectAll, copy, paste, ignore
    case csi(String)

    static func action(for event: NSEvent) -> Self? {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let code = Int(event.keyCode)
        if mods.isEmpty {
            switch code {
            // メニューを閉じる Esc は通し、連打で過去の入力に戻る操作だけを防ぐ。
            case kVK_Escape: return .csi("27;1:2u")
            case kVK_F2, kVK_F3, kVK_F4, kVK_F7, kVK_F8, kVK_F9: return .ignore
            default: return nil
            }
        }
        if mods == .shift {
            switch code {
            case kVK_Tab, kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow: return .ignore
            default: return nil
            }
        }
        if mods.contains(.command) { return nil }
        if mods == .option {
            // 会話を切り替えず、入力欄の単語単位の移動を保つ。
            switch code {
            case kVK_LeftArrow: return .csi("1;5D")
            case kVK_RightArrow: return .csi("1;5C")
            case kVK_UpArrow, kVK_DownArrow: return .ignore
            default: break
            }
        }

        let text = event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers
        guard let key = Ghostty.controlKeyText(text, keyCode: event.keyCode, shift: false)?.lowercased(),
              key.count == 1 else { return nil }
        if mods == .control {
            switch key {
            case "a": return .selectAll
            case "c": return .copy
            case "v": return .paste
            case "a"..."z", "7", "/", "]", " ": return .ignore
            default: return nil
            }
        }
        if mods == [.control, .shift], "acv".contains(key) { return .ignore }
        if mods == [.control, .option], "chv".contains(key) { return .ignore }
        if mods == .option, "bdfzr.,".contains(key) { return .ignore }
        if mods == [.option, .shift], key == "z" { return .ignore }
        return nil
    }
}

extension SurfaceView {
    func handleCodexShortcut(_ event: NSEvent) -> Bool {
        guard !hasMarkedText(), let action = CodexShortcut.action(for: event),
              AgentSessionDetector.isForegroundCodex(foregroundPID) else { return false }
        switch action {
        case .selectAll: selectAll(nil)
        case .copy: copy(nil)
        case .paste: paste(nil)
        case .ignore: break
        case .csi(let sequence):
            onUserInput?()
            performBindingAction("csi:\(sequence)")
        }
        return true
    }
}
