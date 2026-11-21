import AppKit

/// The bar that slides up from the bottom of the screen.
///
/// A panel rather than a plain NSWindow so it can sit at `.statusBar` level over
/// other apps and join every Space without ever becoming the main window.
///
/// `.nonactivatingPanel` is *not* here to keep ClipBar in the background —
/// OverlayController activates the app on purpose, because a panel that never
/// activates gets no key events while another app is frontmost, which kills
/// Escape and type-to-search. Focus returns to the previous app on dismiss, and
/// that is what makes paste land in the right window.
final class OverlayPanel: NSPanel {
    /// Called on Escape. Handled here rather than in SwiftUI: a borderless
    /// panel's hosting view never becomes first responder on its own, so
    /// `.onExitCommand` would never fire.
    var onCancel: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        level = .statusBar
        collectionBehavior = Self.spaceBehavior
        isFloatingPanel = true
        hidesOnDeactivate = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isReleasedWhenClosed = false
        animationBehavior = .none
    }

    /// Follow the user to whichever Space is active, instead of living on all of
    /// them.
    ///
    /// `.canJoinAllSpaces` was the old setting and it is what left the bar on a
    /// desktop Space while a full-screen app was in front: measured on 21/11 as
    /// three ⌘⌥V in seven seconds, each logging `show` with cards, and the bar
    /// sitting on "Mesa 1" when the user went looking. A window "on every Space"
    /// is still placed by the window server, and with three displays and several
    /// full-screen Spaces it did not always pick the one being looked at.
    /// `.moveToActiveSpace` makes each `orderFront` carry the panel to the
    /// active Space; `.auxiliary` + `.fullScreenAuxiliary` let it sit over a
    /// full-screen app. Same recipe Maccy uses for the same kind of panel.
    static let spaceBehavior: NSWindow.CollectionBehavior =
        [.moveToActiveSpace, .auxiliary, .fullScreenAuxiliary, .stationary, .ignoresCycle]

    // Borderless panels refuse key status unless we say otherwise.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}
