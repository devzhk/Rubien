#if os(macOS)
import SwiftUI
import AppKit

struct OverlayScrollView<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        if #available(macOS 26.0, *) {
            // SwiftUI's own scroll view keeps the sidebar column's automatic
            // glass (an AppKit scroll view blocks it). The probe gives it the
            // same mini overlay scrollers as the PDF view.
            ScrollView {
                content.background(ElegantScrollerProbe())
            }
        } else {
            LegacyOverlayScrollView { content }
        }
    }
}

/// Styles the `NSScrollView` behind a SwiftUI `ScrollView` with
/// `applyRubienElegantScrollers()`. Place it in the scroll content; it finds
/// the scroll view once it is in a window, on each update, and again when the
/// system scroller style changes (a mouse plugged in, or the "Show scroll bars"
/// setting), which resets the scroll view's style.
private struct ElegantScrollerProbe: NSViewRepresentable {
    func makeNSView(context: Context) -> ProbeView { ProbeView() }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.styleEnclosingScrollView()
    }

    final class ProbeView: NSView {
        override init(frame: NSRect) {
            super.init(frame: frame)
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(preferredScrollerStyleDidChange),
                name: NSScroller.preferredScrollerStyleDidChangeNotification,
                object: nil)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        @objc private func preferredScrollerStyleDidChange(_ notification: Notification) {
            // After AppKit's own observers have applied the new style.
            DispatchQueue.main.async { [weak self] in self?.styleEnclosingScrollView() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            styleEnclosingScrollView()
        }

        func styleEnclosingScrollView() {
            enclosingScrollView?.applyRubienElegantScrollers()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

private struct LegacyOverlayScrollView<Content: View>: NSViewRepresentable {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.applyRubienElegantScrollers()

        let hostingView = NSHostingView(rootView: AccentedRoot(content: content))
        hostingView.translatesAutoresizingMaskIntoConstraints = false

        scrollView.documentView = hostingView

        // Pinning leading/trailing/top (no bottom) lets NSHostingView's
        // intrinsic height drive scroll content sizing.
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
        ])

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let hostingView = scrollView.documentView as? NSHostingView<AccentedRoot<Content>> else { return }
        hostingView.rootView = AccentedRoot(content: content)
        scrollView.applyRubienElegantScrollers()
        // SwiftUI doesn't re-measure intrinsicContentSize on rootView swap;
        // nudge AppKit to recompute it before the next layout pass.
        DispatchQueue.main.async {
            scrollView.documentView?.invalidateIntrinsicContentSize()
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }
}

/// `NSHostingView` starts a fresh SwiftUI environment — the accent injected
/// at the window root doesn't cross the representable boundary, so re-apply
/// it on this nested root. A concrete wrapper view (rather than exposing the
/// modifier's `ModifiedContent` type app-wide) so the `documentView` cast
/// above has a nameable type.
private struct AccentedRoot<Content: View>: View {
    let content: Content
    var body: some View { content.rubienAccent() }
}
#endif
