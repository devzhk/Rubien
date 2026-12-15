#if os(macOS)
import AppKit
import XCTest
@testable import Rubien

/// The reader's Library button and a Dock click both go through
/// `ContentWindowNotificationRouter`, which knows which library windows are open.
@MainActor
final class LibraryWindowRoutingTests: XCTestCase {
    private var openedWindows = 0
    private var activatedWindows: [NSWindow] = []
    private var appActivations = 0

    private func makeRouter() -> ContentWindowNotificationRouter {
        ContentWindowNotificationRouter(
            activateApplication: { self.appActivations += 1 },
            openContentWindow: { self.openedWindows += 1 },
            activateWindow: { self.activatedWindows.append($0) })
    }

    func testLibraryButtonOpensALibraryWindowWhenNoneIsOpen() {
        let router = makeRouter()

        router.showLibraryWindow()

        XCTAssertEqual(appActivations, 1)
        XCTAssertEqual(openedWindows, 1)
        XCTAssertTrue(activatedWindows.isEmpty)
    }

    func testLibraryButtonBringsBackAnOpenLibraryWindowInsteadOfOpeningAnother() {
        let router = makeRouter()
        let window = NSWindow()
        router.windowAvailable(window)

        router.showLibraryWindow()

        XCTAssertEqual(openedWindows, 0)
        XCTAssertEqual(activatedWindows.count, 1)
        XCTAssertTrue(activatedWindows.first === window)
    }

    func testClosedLibraryWindowIsForgottenSoTheButtonOpensANewOne() {
        let router = makeRouter()
        let window = NSWindow()
        router.windowAvailable(window)
        router.windowAvailable(window) // SwiftUI reports the window on every update.

        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        router.showLibraryWindow()

        XCTAssertEqual(openedWindows, 1)
        XCTAssertTrue(activatedWindows.isEmpty)
    }

    func testDockClickReopensTheLibraryOnlyWhenItWasClosed() {
        let router = makeRouter()
        let window = NSWindow()
        router.windowAvailable(window)

        // A library window is open, even if behind a reader or minimized:
        // the Dock click keeps AppKit's usual behavior.
        XCTAssertTrue(router.reopenLibraryIfClosed())
        XCTAssertEqual(openedWindows, 0)

        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)

        XCTAssertFalse(router.reopenLibraryIfClosed())
        XCTAssertEqual(openedWindows, 1)
    }
}
#endif
