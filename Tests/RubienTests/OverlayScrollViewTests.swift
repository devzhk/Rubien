#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import Rubien

/// Reader sidebars scroll through `OverlayScrollView`. On macOS 26+ it is a
/// SwiftUI `ScrollView`, which must still get the PDF view's mini scrollers.
@MainActor
final class OverlayScrollViewTests: XCTestCase {

    func testSidebarScrollViewUsesMiniOverlayScrollers() throws {
        let host = NSHostingView(rootView: OverlayScrollView {
            VStack(alignment: .leading) {
                ForEach(0..<200, id: \.self) { Text("Row \($0)") }
            }
        }
        .frame(width: 220, height: 240))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        // Checks the size only: in a fresh test process, AppKit was seen to
        // reset the first scroll view's style to legacy shortly after creation,
        // with or without the probe.
        let scrollView = try XCTUnwrap(Self.firstScrollView(in: host))
        let scroller = try XCTUnwrap(scrollView.verticalScroller)
        XCTAssertEqual(scroller.controlSize, .mini)
    }

    private static func firstScrollView(in view: NSView) -> NSScrollView? {
        for subview in view.subviews {
            if let scrollView = subview as? NSScrollView { return scrollView }
            if let found = firstScrollView(in: subview) { return found }
        }
        return nil
    }
}
#endif
