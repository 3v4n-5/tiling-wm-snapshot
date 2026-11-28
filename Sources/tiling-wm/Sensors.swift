// Sensors.swift — M1: turn the platform's event zoo into world-model updates.
//
// One AXObserver per regular app: window created / focused-window changed on
// the app element; moved / resized / destroyed / (de)miniaturized per window.
// App launches and terminations via NSWorkspace. Space changes via
// NSWorkspace.activeSpaceDidChangeNotification — M1's experiment: the spike
// could not receive this in a bare CLI, and the whole event model depends on
// it working in a real app context, so every delivery is logged loudly.
//
// Everything lands on the main runloop; the world is only touched there.
// Event-driven throughout — the only timer is a bounded one-shot retry when a
// freshly launched app isn't AX-ready yet (standard AX reality, not polling).

import AppKit
import ApplicationServices

// Private but universally used: stable CGWindowID for an AX window element.
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ out: UnsafeMutablePointer<CGWindowID>) -> AXError

enum SensorEvent {
    case windowAdded(ObservedWindow)
    case windowRemoved(CGWindowID)
    case focusChanged(CGWindowID)
    case minimizedChanged(CGWindowID, Bool)
    case frameChanged(CGWindowID)
    case spaceChanged(UInt64)
    case appsChanged
}

final class Sensors {
    let world: World
    var onEvent: (SensorEvent) -> Void = { _ in }

    func element(for id: CGWindowID) -> AXUIElement? { windowElements[id] }

    /// Re-enumerate every observed app's windows (AXWindows only reports the
    /// current space, so this runs on each space change to pick up its windows).
    func rescanAll() {
        for pid in appElements.keys { rescan(pid: pid) }
    }

    /// Re-enumerate one app's windows. `track` skips known ones, so only windows
    /// whose kAXCreated never reached us are added.
    func rescan(pid: pid_t) {
        guard let appEl = appElements[pid] else { return }
        let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid\(pid)"
        for win in copyWindows(appEl) {
            track(windowElement: win, pid: pid, app: name)
        }
    }

    private var observers: [pid_t: AXObserver] = [:]
    private var appElements: [pid_t: AXUIElement] = [:]
    private var windowElements: [CGWindowID: AXUIElement] = [:]

    init(world: World) {
        self.world = world
    }

    // ---- lifecycle ----------------------------------------------------------

    func start() {
        let nc = NSWorkspace.shared.notificationCenter

        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.attach(app: app, retry: 8)
        }
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.detach(pid: app.processIdentifier, name: app.localizedName ?? "?")
        }
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            // Self-heal: an app that wasn't AX-ready in time at launch never got
            // an observer and would stay unmanaged forever. Activation is a free,
            // frequent signal that it is alive now — try again.
            if self.observers[app.processIdentifier] == nil {
                self.attach(app: app, retry: 2)
            } else {
                // An observer attached while the app was still starting can miss
                // kAXCreated for its first window (Chrome after an update relaunch,
                // 2026-11-06), leaving it unmanaged until a space switch.
                self.rescan(pid: app.processIdentifier)
            }
            self.refreshFocus(pid: app.processIdentifier)
        }

        // THE M1 EXPERIMENT — does this arrive in a real app context?
        nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let sid = Spaces.currentID()
            self.world.setCurrentSpace(sid)
            Log.info("sensor: SPACE CHANGED -> id=\(sid)")
            self.onEvent(.spaceChanged(sid))
        }

        world.setCurrentSpace(Spaces.currentID())
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            attach(app: app, retry: 0)
        }
        if let front = NSWorkspace.shared.frontmostApplication {
            refreshFocus(pid: front.processIdentifier)
        }
        Log.info("sensors: started — observing \(observers.count) apps, \(world.windows.count) windows")
    }

    // ---- per-app attachment -------------------------------------------------

    private func attach(app: NSRunningApplication, retry: Int) {
        guard app.activationPolicy == .regular else { return }
        let pid = app.processIdentifier
        guard pid != ProcessInfo.processInfo.processIdentifier, observers[pid] == nil else { return }
        let name = app.localizedName ?? "pid\(pid)"

        var obs: AXObserver?
        let cb: AXObserverCallback = { _, element, notification, refcon in
            let me = Unmanaged<Sensors>.fromOpaque(refcon!).takeUnretainedValue()
            me.handleAX(notification as String, element: element)
        }
        guard AXObserverCreate(pid, cb, &obs) == .success, let obs else {
            Log.info("sensor: AXObserverCreate failed for \(name)")
            return
        }
        let appEl = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let appNotifs = [kAXCreatedNotification, kAXFocusedWindowChangedNotification]
        var ok = true
        for n in appNotifs {
            let err = AXObserverAddNotification(obs, appEl, n as CFString, refcon)
            if err != .success { ok = false }
        }
        if !ok {
            // Freshly launched apps often aren't AX-ready; one-shot bounded retries.
            if retry > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.attach(app: app, retry: retry - 1)
                }
            } else {
                Log.info("sensor: could not observe \(name) (app not AX-ready)")
            }
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observers[pid] = obs
        appElements[pid] = appEl
        for win in copyWindows(appEl) {
            track(windowElement: win, pid: pid, app: name)
        }
        Log.info("sensor: observing \(name) (pid \(pid))")
        onEvent(.appsChanged)
    }

    private func detach(pid: pid_t, name: String) {
        if let obs = observers.removeValue(forKey: pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        appElements.removeValue(forKey: pid)
        let gone = world.windows.values.filter { $0.pid == pid }.map(\.id)
        windowElements = windowElements.filter { id, _ in !gone.contains(id) }
        world.removeApp(pid: pid)
        Log.info("sensor: app terminated \(name) (pid \(pid))")
        for id in gone { onEvent(.windowRemoved(id)) }
    }

    // ---- window tracking ----------------------------------------------------

    private func track(windowElement el: AXUIElement, pid: pid_t, app: String) {
        guard role(of: el) == kAXWindowRole as String else { return }
        var wid: CGWindowID = 0
        guard _AXUIElementGetWindow(el, &wid) == .success, wid != 0 else { return }
        guard world.windows[wid] == nil else { return }

        guard let obs = observers[pid] else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXUIElementDestroyedNotification, kAXWindowMovedNotification,
                  kAXWindowResizedNotification, kAXWindowMiniaturizedNotification,
                  kAXWindowDeminiaturizedNotification] {
            AXObserverAddNotification(obs, el, n as CFString, refcon)
        }
        windowElements[wid] = el
        let win = ObservedWindow(
            id: wid, pid: pid, app: app,
            frame: frame(of: el),
            minimized: boolAttr(el, kAXMinimizedAttribute),
            focused: false)
        world.upsert(win)
        Log.info("sensor: + window \(app) id=\(wid)")
        onEvent(.windowAdded(win))
    }

    private func handleAX(_ notification: String, element: AXUIElement) {
        switch notification {
        case kAXCreatedNotification as String:
            var pid: pid_t = 0
            AXUIElementGetPid(element, &pid)
            let app = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid\(pid)"
            track(windowElement: element, pid: pid, app: app)
        case kAXFocusedWindowChangedNotification as String:
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(element, &wid) == .success {
                world.setFocus(id: wid)
                onEvent(.focusChanged(wid))
            }
        case kAXUIElementDestroyedNotification as String:
            if let wid = id(of: element) {
                windowElements.removeValue(forKey: wid)
                if let w = world.windows[wid] {
                    Log.info("sensor: - window \(w.app) id=\(wid)")
                }
                world.remove(id: wid)
                onEvent(.windowRemoved(wid))
            }
        case kAXWindowMovedNotification as String, kAXWindowResizedNotification as String:
            if let wid = id(of: element) {
                world.setFrame(id: wid, frame(of: element))
                onEvent(.frameChanged(wid))
            }
        case kAXWindowMiniaturizedNotification as String:
            if let wid = id(of: element) {
                world.setMinimized(id: wid, true)
                onEvent(.minimizedChanged(wid, true))
            }
        case kAXWindowDeminiaturizedNotification as String:
            if let wid = id(of: element) {
                world.setMinimized(id: wid, false)
                onEvent(.minimizedChanged(wid, false))
            }
        default:
            break
        }
    }

    /// Re-read an app's focused window and republish it. Called on activation, and
    /// after a space switch: our idea of focus otherwise still belongs to the space
    /// we left, which leaves the new space's bar not knowing which column is on.
    func refreshFocus(pid: pid_t) {
        guard let appEl = appElements[pid] else { return }
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &value) == .success,
           let el = value, CFGetTypeID(el) == AXUIElementGetTypeID() {
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(el as! AXUIElement, &wid) == .success {
                world.setFocus(id: wid)
                onEvent(.focusChanged(wid))
            }
        }
    }

    // ---- AX helpers ---------------------------------------------------------

    private func id(of el: AXUIElement) -> CGWindowID? {
        var wid: CGWindowID = 0
        if _AXUIElementGetWindow(el, &wid) == .success, wid != 0 { return wid }
        // Destroyed elements can refuse the call — fall back to a CFEqual scan.
        return windowElements.first(where: { CFEqual($0.value, el) })?.key
    }

    private func copyWindows(_ appEl: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &value) == .success,
              let arr = value as? [AXUIElement] else { return [] }
        return arr
    }

    private func role(of el: AXUIElement) -> String {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &value)
        return value as? String ?? ""
    }

    private func frame(of el: AXUIElement) -> CGRect {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        var pos = CGPoint.zero
        var size = CGSize.zero
        if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
           let p = posRef, CFGetTypeID(p) == AXValueGetTypeID() {
            AXValueGetValue(p as! AXValue, .cgPoint, &pos)
        }
        if AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
           let s = sizeRef, CFGetTypeID(s) == AXValueGetTypeID() {
            AXValueGetValue(s as! AXValue, .cgSize, &size)
        }
        return CGRect(origin: pos, size: size)
    }

    private func boolAttr(_ el: AXUIElement, _ attr: String) -> Bool {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(el, attr as CFString, &value)
        return (value as? Bool) ?? false
    }
}
