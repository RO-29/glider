import Foundation

/// Delegates text command entry cleanly to the unified non-activating bottom StatusPill input.
@MainActor
public final class CommandBarController {
    public static let shared = CommandBarController()

    public var onSubmit: (@MainActor (String) -> Void)?
    public var onSwitchToVoice: (@MainActor () -> Void)?

    private init() {}

    public func toggle() {
        StatusPillController.shared.toggleInput()
    }

    public func show(prefill: String? = nil) {
        StatusPillController.shared.openInput(prefill: prefill)
    }

    public func hide(restoreFocus: Bool = false) {
        _ = restoreFocus
        StatusPillController.shared.closeInput(clearDraft: false)
    }

    public static func isFocusIndependentCommand(_ prompt: String) -> Bool {
        guard let local = LocalCommandRouter.parse(prompt) else { return false }
        switch local {
        case .stop, .clearOverlays, .openApp, .openURL, .openFolder:
            return true
        case .tileWindow, .scroll, .scrollAgain, .hotkey, .clickAtPointer, .undo, .typeText:
            return false
        }
    }

    public static func classify(_ prompt: String) -> Bool {
        isFocusIndependentCommand(prompt)
    }
}
