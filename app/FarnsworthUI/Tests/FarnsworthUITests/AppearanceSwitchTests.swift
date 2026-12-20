import XCTest
import AppKit
import SwiftUI
@testable import FarnsworthUI

/// GRE-533: switching light/dark with a compose window open left the text already typed (and the caret)
/// in the old colour: dark text on a dark surface.
@MainActor
final class AppearanceSwitchTests: XCTestCase {
    @Observable @MainActor final class State {
        var text = NSAttributedString(string: "")
        var palette: Palette = .dark
    }

    private struct Host: View {
        @Bindable var state: State
        var body: some View {
            RichTextEditor(text: $state.text)
                .frame(width: 400, height: 300)
                .environment(\.palette, state.palette)
        }
    }

    private func textView(in view: NSView) -> NSTextView? {
        if let tv = view as? NSTextView { return tv }
        for sub in view.subviews { if let tv = textView(in: sub) { return tv } }
        return nil
    }

    private func pump() { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }

    private func luminance(_ c: NSColor?) -> CGFloat {
        guard let s = c?.usingColorSpace(.sRGB) else { return -1 }
        return (s.redComponent + s.greenComponent + s.blueComponent) / 3
    }

    func testTypedTextAndCaretFollowAnAppearanceSwitch() throws {
        let state = State()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Host(state: state))
        pump()
        let tv = try XCTUnwrap(textView(in: window.contentView!))
        window.makeFirstResponder(tv)
        tv.insertText("Hello there", replacementRange: tv.selectedRange())
        pump()
        let typedDark = tv.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertGreaterThan(luminance(typedDark), 0.5, "precondition: dark mode types light text")

        state.palette = .light
        pump()

        let typed = tv.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertLessThan(luminance(typed), 0.5, "typed text kept its dark-mode colour on a light surface")
        XCTAssertLessThan(luminance(tv.insertionPointColor), 0.5, "the caret kept its dark-mode colour")
    }
}
