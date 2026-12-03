#if os(macOS)
import Foundation

/// The size of Assistant conversation text: the transcript and the text typed
/// into the composer. Settings → Assistant stores it as a point size under
/// `RubienPreferences.assistantChatTextSizeKey`, which views observe with
/// `@AppStorage`.
///
/// The transcript renderer's CSS is laid out at a 14 px base, so the transcript
/// applies a size as page zoom (`scale`): text, spacing, tool rows and document
/// cards stay in proportion. The native composer uses the point size directly.
enum AssistantChatTextSize {
    static let defaultPointSize: Double = 14

    /// The sizes Settings offers.
    static let pointSizes: [Double] = [12, 13, 14, 15, 16, 18, 20]

    /// The offered size nearest to a stored value, so a value written outside
    /// Settings still shows as a choice. The default for a non-finite value.
    static func pointSize(forStored stored: Double) -> Double {
        guard stored.isFinite else { return defaultPointSize }
        return pointSizes.min { abs($0 - stored) < abs($1 - stored) } ?? defaultPointSize
    }

    /// The stored size relative to the default.
    static func scale(forStored stored: Double) -> Double {
        pointSize(forStored: stored) / defaultPointSize
    }

    /// The next offered size up (⌘+), or nil at the largest.
    static func larger(than stored: Double) -> Double? {
        let current = pointSize(forStored: stored)
        return pointSizes.first { $0 > current }
    }

    /// The next offered size down (⌘−), or nil at the smallest.
    static func smaller(than stored: Double) -> Double? {
        let current = pointSize(forStored: stored)
        return pointSizes.last { $0 < current }
    }
}
#endif
