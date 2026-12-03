#if os(macOS)
import AppKit
import XCTest
@testable import Rubien

@MainActor
final class AssistantChatTextSizeTests: XCTestCase {

    func testOfferedSizesIncludeTheDefaultAndMapToThemselves() {
        XCTAssertTrue(AssistantChatTextSize.pointSizes.contains(AssistantChatTextSize.defaultPointSize))
        for size in AssistantChatTextSize.pointSizes {
            XCTAssertEqual(AssistantChatTextSize.pointSize(forStored: size), size)
        }
    }

    func testStoredValuesOutsideTheChoicesSnapToTheNearestChoice() {
        XCTAssertEqual(AssistantChatTextSize.pointSize(forStored: 0), 12)
        XCTAssertEqual(AssistantChatTextSize.pointSize(forStored: 13.4), 13)
        XCTAssertEqual(AssistantChatTextSize.pointSize(forStored: 19.5), 20)
        XCTAssertEqual(AssistantChatTextSize.pointSize(forStored: 72), 20)
        XCTAssertEqual(AssistantChatTextSize.pointSize(forStored: .nan), 14)
        XCTAssertEqual(AssistantChatTextSize.pointSize(forStored: .infinity), 14)
    }

    func testScaleIsRelativeToTheRendererBase() {
        XCTAssertEqual(AssistantChatTextSize.scale(forStored: 14), 1)
        XCTAssertEqual(AssistantChatTextSize.scale(forStored: 18), 18.0 / 14.0, accuracy: 1e-9)
    }

    func testShortcutsStepThroughTheOfferedSizesAndStopAtTheEnds() {
        XCTAssertEqual(AssistantChatTextSize.larger(than: 14), 15)
        XCTAssertEqual(AssistantChatTextSize.larger(than: 16), 18)
        XCTAssertNil(AssistantChatTextSize.larger(than: 20))
        XCTAssertEqual(AssistantChatTextSize.smaller(than: 14), 13)
        XCTAssertEqual(AssistantChatTextSize.smaller(than: 18), 16)
        XCTAssertNil(AssistantChatTextSize.smaller(than: 12))
        // A stored value between choices steps from the choice it shows as (16).
        XCTAssertEqual(AssistantChatTextSize.larger(than: 16.8), 18)
        XCTAssertEqual(AssistantChatTextSize.smaller(than: 16.8), 15)
    }

    func testOnlyAPlainCommandEqualsIsTakenByTheMonitor() throws {
        func key(_ characters: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 24))
        }
        XCTAssertTrue(AssistantTextSizeCommands.isPlainCommandEquals(try key("=", .command)))
        XCTAssertTrue(AssistantTextSizeCommands.isPlainCommandEquals(try key("=", [.command, .capsLock])))
        XCTAssertFalse(AssistantTextSizeCommands.isPlainCommandEquals(try key("+", [.command, .shift])))
        XCTAssertFalse(AssistantTextSizeCommands.isPlainCommandEquals(try key("=", [.command, .option])))
        XCTAssertFalse(AssistantTextSizeCommands.isPlainCommandEquals(try key("=", [])))
        XCTAssertFalse(AssistantTextSizeCommands.isPlainCommandEquals(try key("-", .command)))

        // ⌘= reaches the menu as the ⇧⌘= press that types "+".
        let plus = try XCTUnwrap(AssistantTextSizeCommands.commandPlus(like: try key("=", .command)))
        XCTAssertEqual(plus.charactersIgnoringModifiers, "+")
        XCTAssertEqual(plus.modifierFlags.intersection([.command, .shift, .option, .control]), [.command, .shift])
    }

    func testComposerStartsAtTheRequestedSize() {
        XCTAssertEqual(ComposerTextView.makeTextView().font?.pointSize, 14)
        XCTAssertEqual(ComposerTextView.makeTextView(fontSize: 18).font?.pointSize, 18)
    }

    func testChangingTheSizeResizesExistingAndNextTypedText() throws {
        let textView = ComposerTextView.makeTextView()
        textView.string = "Existing draft"

        ComposerTextView.applyFontSize(18, to: textView)

        let storage = try XCTUnwrap(textView.textStorage)
        let existing = storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertEqual(existing?.pointSize, 18)
        let typing = textView.typingAttributes[.font] as? NSFont
        XCTAssertEqual(typing?.pointSize, 18)
    }

    func testTextFromBeforeASizeChangeIsResizedWhenItComesBack() throws {
        // Undo can restore text with the attributes it had when it was deleted.
        let textView = ComposerTextView.makeTextView(fontSize: 18)
        textView.string = "Draft"
        let storage = try XCTUnwrap(textView.textStorage)
        storage.append(NSAttributedString(
            string: " restored", attributes: [.font: NSFont.systemFont(ofSize: 14)]))

        ComposerTextView.applyFontSize(18, to: textView)

        storage.enumerateAttribute(.font, in: NSRange(location: 0, length: storage.length)) { font, _, _ in
            XCTAssertEqual((font as? NSFont)?.pointSize, 18)
        }
    }
}
#endif
