#if os(macOS)
import XCTest
@testable import Rubien

final class ReaderChromeInteractionTests: XCTestCase {
    func testReaderResizeHitTargetsShareOneComfortableWidthWithoutVisualHandle() {
        XCTAssertGreaterThanOrEqual(ReaderResizeMetrics.hitTargetWidth, 18)
        XCTAssertFalse(ReaderResizeMetrics.showsVisualHandle)
        XCTAssertTrue(ReaderResizeMetrics.usesExplicitResizeCursor)
        XCTAssertTrue(ReaderResizeMetrics.usesNativeResizeCursorTracking)
        XCTAssertEqual(FloatingPanelMetrics.resizeHitTargetWidth, ReaderResizeMetrics.hitTargetWidth)
        XCTAssertEqual(PDFReaderMetrics.sidebarResizeHitTargetWidth, ReaderResizeMetrics.hitTargetWidth)
    }

    func testFloatingPanelWidthClampsLeadingEdgeDragToRange() {
        XCTAssertEqual(
            FloatingPanelMetrics.width(afterLeadingEdgeTranslation: -500, from: 320, in: 300...640),
            640
        )
        XCTAssertEqual(
            FloatingPanelMetrics.width(afterLeadingEdgeTranslation: 500, from: 320, in: 300...640),
            300
        )
        XCTAssertEqual(
            FloatingPanelMetrics.width(afterLeadingEdgeTranslation: -80, from: 320, in: 300...640),
            400
        )
        // A stored width the window can't show: the drag starts from what's on
        // screen, so the first points of a drag move the edge.
        XCTAssertEqual(
            FloatingPanelMetrics.width(afterLeadingEdgeTranslation: 100, from: 1_040, in: 420...651),
            551
        )
        XCTAssertEqual(
            FloatingPanelMetrics.width(afterLeadingEdgeTranslation: -100, from: 1_040, in: 420...651),
            651
        )
    }

    func testAssistantSidebarCanResizeToWideConversationLayout() {
        XCTAssertEqual(AssistantSidebarMetrics.composerHorizontalInset, 12)
        XCTAssertEqual(AssistantSidebarMetrics.minimumWidth, 420)
        // The panel opens at its minimum, or wide enough for the dictation
        // controls where dictation is offered.
        XCTAssertEqual(
            WebReaderMetrics.defaultChatPanelWidth,
            DictationEngines.isSupported ? 460 : 420
        )
        XCTAssertEqual(WebReaderMetrics.defaultChatPanelWidth, AssistantSidebarMetrics.defaultWidth)
    }

    func testAssistantPanelLimitIsAShareOfTheWindow() {
        // 65% of the window, whatever its size.
        XCTAssertEqual(AssistantSidebarMetrics.widthRange(windowWidth: 2_000, reservedWidth: 400), 420...1_300)
        XCTAssertEqual(AssistantSidebarMetrics.widthRange(windowWidth: 3_000, reservedWidth: 400), 420...1_950)
        // Less where the reader's own content needs the room.
        XCTAssertEqual(AssistantSidebarMetrics.widthRange(windowWidth: 1_500, reservedWidth: 649), 420...851)
        // Too narrow for both: the panel keeps its minimum.
        XCTAssertEqual(AssistantSidebarMetrics.widthRange(windowWidth: 800, reservedWidth: 649), 420...420)
        // Not measured yet: only the minimum applies.
        XCTAssertEqual(
            FloatingPanelMetrics.clamped(
                900,
                to: AssistantSidebarMetrics.widthRange(windowWidth: nil, reservedWidth: 649)),
            900
        )

        // A narrower window shows the chosen width clamped, and keeps the choice.
        let narrow = AssistantSidebarMetrics.widthRange(windowWidth: 1_000, reservedWidth: 400)
        XCTAssertEqual(narrow, 420...600)
        XCTAssertEqual(FloatingPanelMetrics.clamped(900, to: narrow), 600)
        XCTAssertEqual(FloatingPanelMetrics.clamped(300, to: narrow), 420)
        XCTAssertEqual(FloatingPanelMetrics.clamped(500, to: narrow), 500)
    }

    func testPDFAssistantPanelLeavesTheOutlineAndPlaneTheirFloors() {
        let outline: CGFloat = 225
        let reserved = PDFReaderMetrics.chatPanelReservedWidth(outlineSidebarWidth: outline)
        XCTAssertEqual(
            reserved,
            outline + PDFReaderMetrics.sidebarVisibleDividerWidth
                + PDFReaderMetrics.planeInset * 2 + PDFReaderMetrics.minimumPlaneWidth
                + PDFReaderMetrics.chatPanelGap
        )
        XCTAssertEqual(reserved, 649)
        func range(_ window: CGFloat, outline: CGFloat?) -> ClosedRange<CGFloat> {
            AssistantSidebarMetrics.widthRange(
                windowWidth: window,
                reservedWidth: PDFReaderMetrics.chatPanelReservedWidth(outlineSidebarWidth: outline))
        }
        // With the outline open, the outline and the plane's floor limit a
        // 1500-pt window before 65% does.
        XCTAssertEqual(range(1_500, outline: outline).upperBound, 1_500 - reserved)
        // With it hidden, the panel gets 65% of the window.
        XCTAssertEqual(range(1_500, outline: nil).upperBound, 975)
        XCTAssertEqual(range(3_000, outline: outline).upperBound, 1_950)
        XCTAssertEqual(range(900, outline: outline), 420...420)
    }

    func testWebAssistantPanelLeavesTheDocumentItsFloor() {
        let sidebar: CGFloat = 225
        func range(_ window: CGFloat, sidebar: CGFloat?) -> ClosedRange<CGFloat> {
            AssistantSidebarMetrics.widthRange(
                windowWidth: window,
                reservedWidth: WebReaderMetrics.chatPanelReservedWidth(annotationSidebarWidth: sidebar))
        }
        // Sidebar + divider + the document's floor + the card's inset leave 942.
        XCTAssertEqual(
            sidebar + WebReaderMetrics.sidebarVisibleDividerWidth
                + WebReaderMetrics.contentMinimumWidth(chatVisible: true)
                + WebReaderMetrics.chatTrailingInset + range(1_500, sidebar: sidebar).upperBound,
            1_500
        )
        XCTAssertEqual(range(1_500, sidebar: nil).upperBound, 975)
    }

    func testWebReaderWindowFloorIgnoresHowWideTheCardWasDragged() {
        // The card was dragged to its cap with the notes hidden; showing the notes
        // must not push the floor past the window. The floor counts the card at
        // its minimum, and the card shows less instead.
        let window: CGFloat = 1_200
        let floorWithNotes = WebReaderMetrics.minimumReadableWidth(
            chatVisible: true, annotationSidebarVisible: true, annotationSidebarWidth: 225)
        XCTAssertLessThanOrEqual(floorWithNotes, window)
        // At that floor the document still gets its own minimum beside the card.
        let cardAtFloor = AssistantSidebarMetrics.widthRange(
            windowWidth: floorWithNotes,
            reservedWidth: WebReaderMetrics.chatPanelReservedWidth(annotationSidebarWidth: 225)
        ).upperBound
        XCTAssertEqual(cardAtFloor, AssistantSidebarMetrics.minimumWidth)
    }

    func testPDFSidebarWidthClampsTrailingEdgeDragToRange() {
        XCTAssertEqual(
            PDFReaderMetrics.sidebarWidth(
                afterTrailingEdgeTranslation: -500,
                from: PDFReaderMetrics.defaultSidebarWidth,
                in: PDFReaderMetrics.sidebarWidthRange),
            200
        )
        XCTAssertEqual(
            PDFReaderMetrics.sidebarWidth(
                afterTrailingEdgeTranslation: 500,
                from: PDFReaderMetrics.defaultSidebarWidth,
                in: PDFReaderMetrics.sidebarWidthRange),
            400
        )
        XCTAssertEqual(
            PDFReaderMetrics.sidebarWidth(
                afterTrailingEdgeTranslation: 60,
                from: PDFReaderMetrics.defaultSidebarWidth,
                in: PDFReaderMetrics.sidebarWidthRange),
            285
        )
    }

    func testReaderSidebarsUseNarrowerDefaultsWithinTheirResizeFloors() {
        XCTAssertEqual(PDFReaderMetrics.defaultSidebarWidth, 225)
        XCTAssertTrue(PDFReaderMetrics.sidebarWidthRange.contains(PDFReaderMetrics.defaultSidebarWidth))
        XCTAssertEqual(WebReaderMetrics.defaultAnnotationSidebarWidth, 225)
        XCTAssertEqual(
            WebReaderMetrics.defaultAnnotationSidebarWidth,
            WebReaderMetrics.annotationSidebarMinWidth)
    }

    func testReaderSidebarStoredWidthsAreClampedToSupportedRanges() {
        XCTAssertEqual(PDFReaderMetrics.restoredSidebarWidth(nil), 225)
        XCTAssertEqual(PDFReaderMetrics.restoredSidebarWidth(150), 200)
        XCTAssertEqual(PDFReaderMetrics.restoredSidebarWidth(450), 400)
        XCTAssertEqual(WebReaderMetrics.restoredAnnotationSidebarWidth(nil), 225)
        XCTAssertEqual(WebReaderMetrics.restoredAnnotationSidebarWidth(150), 225)
        XCTAssertEqual(WebReaderMetrics.restoredAnnotationSidebarWidth(450), 400)
        XCTAssertEqual(
            WebReaderMetrics.annotationSidebarWidth(
                afterTrailingEdgeTranslation: 60,
                from: WebReaderMetrics.defaultAnnotationSidebarWidth),
            285)
    }

    func testWebReaderWindowFloorTracksRememberedSidebarWidth() {
        let defaultFloor = WebReaderMetrics.minimumReadableWidth(
            chatVisible: true,
            annotationSidebarVisible: true,
            annotationSidebarWidth: 225)
        let widerFloor = WebReaderMetrics.minimumReadableWidth(
            chatVisible: true,
            annotationSidebarVisible: true,
            annotationSidebarWidth: 325)
        XCTAssertEqual(widerFloor - defaultFloor, 100)
    }

    func testWebReaderNotesAndAssistantFitDefaultReaderWidth() {
        XCTAssertLessThanOrEqual(
            WebReaderMetrics.minimumReadableWidth(
                chatVisible: true,
                annotationSidebarVisible: true
            ),
            ReaderWindowMetrics.defaultPreferredWidth
        )
    }

    func testWebReaderInitialWindowMinTracksAssistantVisibilityWithNotesAlwaysOn() {
        // The open-time floor covers the notes sidebar (always starts visible) plus
        // the assistant when the preference shows it — and drops the assistant's
        // share when it's hidden, so a chat-off user isn't pinned to the wide floor.
        XCTAssertEqual(
            WebReaderMetrics.initialWindowMinWidth(chatVisible: true),
            WebReaderMetrics.minimumReadableWidth(
                chatVisible: true,
                annotationSidebarVisible: true
            )
        )
        XCTAssertEqual(
            WebReaderMetrics.initialWindowMinWidth(chatVisible: false),
            WebReaderMetrics.minimumReadableWidth(
                chatVisible: false,
                annotationSidebarVisible: true
            )
        )
        XCTAssertLessThan(
            WebReaderMetrics.initialWindowMinWidth(chatVisible: false),
            WebReaderMetrics.initialWindowMinWidth(chatVisible: true)
        )
    }

    func testWebReaderHiddenPanelsFloorIsTheContentOnlyMinimum() {
        // With both panels hidden the live floor is the bare content minimum —
        // well under the old unconditional worst-case (972) that pinned every
        // web reader regardless of panel state.
        let bothHidden = WebReaderMetrics.minimumReadableWidth(
            chatVisible: false, annotationSidebarVisible: false)
        XCTAssertEqual(bothHidden, WebReaderMetrics.contentMinimumWidth(chatVisible: false))
        XCTAssertLessThan(bothHidden, WebReaderMetrics.initialWindowMinWidth(chatVisible: true))
    }

    func testSegmentedControlHoverDoesNotOverrideActiveSegmentHighlight() {
        XCTAssertEqual(
            ReaderSegmentedControlMetrics.highlightOpacity(isActive: true, isHovered: true),
            ReaderSegmentedControlMetrics.activeHighlightOpacity
        )
        XCTAssertEqual(
            ReaderSegmentedControlMetrics.highlightOpacity(isActive: false, isHovered: true),
            ReaderSegmentedControlMetrics.hoverHighlightOpacity
        )
        XCTAssertEqual(
            ReaderSegmentedControlMetrics.highlightOpacity(isActive: false, isHovered: false),
            0
        )
    }

    func testReaderPreferredSizeUsesDesiredClampedToMinimumAndScreen() {
        let large = NSRect(x: 0, y: 0, width: 3000, height: 2000)
        let minSize = NSSize(width: 800, height: 600)

        // nil desired → the default preferred size on a roomy screen.
        XCTAssertEqual(
            ReaderWindowMetrics.preferredWindowSize(minSize: minSize, desired: nil, visibleFrame: large),
            NSSize(width: ReaderWindowMetrics.defaultPreferredWidth,
                   height: ReaderWindowMetrics.defaultPreferredHeight))

        // A remembered size within range is used verbatim.
        XCTAssertEqual(
            ReaderWindowMetrics.preferredWindowSize(
                minSize: minSize, desired: NSSize(width: 1400, height: 900), visibleFrame: large),
            NSSize(width: 1400, height: 900))

        // Smaller than the window minimum → clamped up to the minimum.
        XCTAssertEqual(
            ReaderWindowMetrics.preferredWindowSize(
                minSize: minSize, desired: NSSize(width: 500, height: 400), visibleFrame: large),
            minSize)

        // Larger than the screen → clamped to the visible frame minus the inset.
        let small = NSRect(x: 0, y: 0, width: 1100, height: 900)
        let clamped = ReaderWindowMetrics.preferredWindowSize(
            minSize: minSize, desired: NSSize(width: 5000, height: 5000), visibleFrame: small)
        XCTAssertEqual(clamped.width, small.width - ReaderWindowMetrics.visibleFrameInset)
        XCTAssertEqual(clamped.height, small.height - ReaderWindowMetrics.visibleFrameInset)

        // Screen cap below the minimum (tiny display) → the minimum still wins,
        // matching what AppKit enforces via window.minSize.
        let tiny = NSRect(x: 0, y: 0, width: 700, height: 500)
        XCTAssertEqual(
            ReaderWindowMetrics.preferredWindowSize(minSize: minSize, desired: nil, visibleFrame: tiny),
            minSize)
    }
}
#endif
