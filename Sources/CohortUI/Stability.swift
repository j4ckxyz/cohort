import AppKit
import SwiftUI

/// What keeps a layout that won't settle from taking the app down with it.
public enum Stability {
    /// AppKit's setting for what it does when a window asks for too many rounds of layout in one frame.
    static let layoutLimitIsFatal = "NSWindowAssertWhenDisplayCycleLimitReached"

    /// Call first thing at launch, before any window exists.
    ///
    /// While a window is laid out, its views may ask for another round. AppKit counts the rounds, and
    /// past as many as the window has views it raises an exception that ends the app: a screen that
    /// can't settle on a size becomes a crash at launch, which nobody can get past to fix anything.
    /// With this off AppKit logs it instead, leaves that round out and draws the frame with what it has.
    public static func install() {
        UserDefaults.standard.register(defaults: [layoutLimitIsFatal: false])
    }
}

extension View {
    /// Size limits for a column of a window that don't depend on what the column shows.
    ///
    /// Each column is a view of its own, and tells the window how small and large its content can be.
    /// Left to the content, those limits change whenever it does (a spinner becoming an error, a
    /// chat loading), every change makes the window lay out again, and the columns sit over one
    /// another, so one column's change moves the others' limits too. That is the loop `Stability`
    /// is there for. So the limits are fixed here: the columns' widths come from the split view,
    /// and their content fits what it's given.
    func columnLimits(width: CGFloat) -> some View {
        frame(minWidth: 0, idealWidth: width, maxWidth: .infinity, minHeight: 0, idealHeight: 480, maxHeight: .infinity)
    }

    /// For a screen that is neither a list nor a chat: centred in the space it has, and scrolling
    /// when the window is too short for it, rather than running off both ends.
    func scrollsWhenShort() -> some View {
        ScrollsWhenShort { self }
    }
}

private struct ScrollsWhenShort<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        GeometryReader { space in
            ScrollView {
                content.frame(maxWidth: .infinity, minHeight: space.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}
