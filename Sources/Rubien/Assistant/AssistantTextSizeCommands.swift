#if os(macOS)
import AppKit
import SwiftUI

/// View-menu shortcuts for the Assistant text size (Settings → Assistant →
/// Text size): ⌘+ and ⌘− step through the offered sizes, ⌘0 restores the
/// default. The size is one app-wide setting, so they work from any window.
/// (Limiting them to windows that show a conversation was tried: SwiftUI never
/// updated a focused value published from a reader window, which AppKit hosts.)
struct AssistantTextSizeCommands: Commands {
    @AppStorage(RubienPreferences.assistantChatTextSizeKey)
    private var chatTextSize = AssistantChatTextSize.defaultPointSize

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Divider()
            Button("Bigger Assistant Text") {
                if let size = AssistantChatTextSize.larger(than: chatTextSize) {
                    chatTextSize = size
                }
            }
            .keyboardShortcut("+", modifiers: .command)
            .disabled(AssistantChatTextSize.larger(than: chatTextSize) == nil)

            Button("Smaller Assistant Text") {
                if let size = AssistantChatTextSize.smaller(than: chatTextSize) {
                    chatTextSize = size
                }
            }
            .keyboardShortcut("-", modifiers: .command)
            .disabled(AssistantChatTextSize.smaller(than: chatTextSize) == nil)

            Button("Default Assistant Text Size") {
                chatTextSize = AssistantChatTextSize.defaultPointSize
            }
            .keyboardShortcut("0", modifiers: .command)
            .disabled(AssistantChatTextSize.pointSize(forStored: chatTextSize)
                == AssistantChatTextSize.defaultPointSize)
        }
    }

    /// A "+" key equivalent needs Shift on layouts that type + as ⇧=, so a plain
    /// ⌘= (what browsers also accept for zooming in) would not reach the menu
    /// item. The monitor hands ⌘= to the main menu as ⌘+, so the menu item's
    /// enabled state applies to both. Returns the monitor; the app keeps it for
    /// its lifetime.
    static func installCommandEqualsMonitor() -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard isPlainCommandEquals(event),
                  NSApp.modalWindow == nil,
                  let plus = commandPlus(like: event),
                  NSApp.mainMenu?.performKeyEquivalent(with: plus) == true
            else { return event }
            return nil
        }
    }

    /// ⌘= with no other modifier. ⇧⌘= types "+" and reaches the menu item.
    static func isPlainCommandEquals(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        return modifiers == .command && event.charactersIgnoringModifiers == "="
    }

    /// The ⇧⌘= key press that types "+", at the same place and time as `event`.
    static func commandPlus(like event: NSEvent) -> NSEvent? {
        NSEvent.keyEvent(
            with: .keyDown,
            location: event.locationInWindow,
            modifierFlags: event.modifierFlags.union(.shift),
            timestamp: event.timestamp,
            windowNumber: event.windowNumber,
            context: nil,
            characters: "+",
            charactersIgnoringModifiers: "+",
            isARepeat: event.isARepeat,
            keyCode: event.keyCode)
    }
}
#endif
