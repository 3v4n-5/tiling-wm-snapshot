// Realizer.swift — M2: make reality converge on the model (DESIGN §2).
//
// The only place AX *writes* happen. Idempotent: callers diff against the
// observed world and only ask for what's actually wrong. Platform ugliness
// (write ordering, apps that need a second nudge) is quarantined here.

import AppKit
import ApplicationServices
import TWMCore

enum Realizer {
    /// Set a window's frame. Position before size (macOS constrains a window
    /// to its screen at its *current* size), then size, then position again —
    /// the standard dance for apps that clamp one attribute against the other.
    static func setFrame(_ el: AXUIElement, _ rect: CGRect) {
        var pos = rect.origin
        var size = rect.size
        if let v = AXValueCreate(.cgPoint, &pos) {
            AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, v)
        }
        if let v = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, v)
        }
        if let v = AXValueCreate(.cgPoint, &pos) {
            AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, v)
        }
    }

    /// Focus a window: activate its app, make the window main, raise it.
    ///
    /// Pointer warping (SPEC §1.3 focus-to-pointer) is DISABLED: with
    /// hover-focus also off, the cursor jumping on every command reads as the
    /// WM "gimping out". Revisit only if hover-focus is turned on, where the
    /// two must move together or they fight.
    static func focus(_ el: AXUIElement, pid: pid_t, frame: CGRect) {
        NSRunningApplication(processIdentifier: pid)?.activate()
        AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(el, kAXRaiseAction as CFString)
    }
}
