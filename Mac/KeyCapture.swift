import AppKit
import ApplicationServices

/// Gets keys to the focused RemoteView. A local monitor takes them before the menus do
/// (so Cmd+Q, Cmd+W and friends reach the host); an event tap, once Accessibility is
/// granted, also takes the ones macOS keeps for itself (Cmd+Space, Ctrl+arrows, all but
/// Cmd+Tab), but only while a remote window is focused.
final class KeyCapture {
    static let shared = KeyCapture()
    private var views = NSHashTable<RemoteView>.weakObjects()
    private var monitor: Any?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var menuOpen = false

    static var systemKeysWanted: Bool {
        get { UserDefaults.standard.object(forKey: "captureSystemKeys") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "captureSystemKeys"); shared.updateTap(prompt: newValue) }
    }

    var tapRunning: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    private init() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] e in
            // With the tap running it has already seen this event and passed it on for us.
            guard let self, !self.tapRunning else { return e }
            return self.focused?.handleKey(e) == true ? nil : e
        }
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.updateTap(prompt: false) // Accessibility may have been granted meanwhile
        }
        nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.views.allObjects.forEach { $0.releaseAll() }
        }
        // A menu (the menu bar or a toolbar menu) takes the keys while it's open.
        nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            self?.menuOpen = true
            self?.views.allObjects.forEach { $0.releaseAll() }
        }
        nc.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            self?.menuOpen = false
        }
        nc.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] n in
            self?.views.allObjects.filter { $0.window === n.object as? NSWindow }.forEach { $0.releaseAll() }
        }
        updateTap(prompt: false)
    }

    private var asked = false

    /// The first remote window asks for Accessibility (once a launch), which the
    /// system shortcuts need; without it only ⌘Tab, ⌘Space and ⌃arrows stay local.
    func register(_ v: RemoteView) {
        views.add(v)
        if !asked, KeyCapture.systemKeysWanted, !tapRunning { asked = true; updateTap(prompt: true) }
    }

    private var focused: RemoteView? {
        guard NSApp.isActive, !menuOpen, let w = NSApp.keyWindow, w.attachedSheet == nil else { return nil }
        return views.allObjects.first { $0.window === w && w.firstResponder === $0 }
    }

    /// Starts or stops the event tap. `prompt`: ask for Accessibility if it's missing.
    func updateTap(prompt: Bool) {
        if !KeyCapture.systemKeysWanted { stopTap(); return }
        if tapRunning { return }
        stopTap() // one macOS turned off (Accessibility revoked) is made again
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        guard AXIsProcessTrustedWithOptions(opts) else { return }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: CGEventMask(mask), callback: { _, type, event, _ in
            KeyCapture.shared.tapped(type, event)
        }, userInfo: nil) else { return }
        tap = t
        tapSource = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    private func stopTap() {
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        tap = nil
        tapSource = nil
    }

    /// Runs on the main run loop for every key on the system: only ours are taken.
    private func tapped(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            views.allObjects.forEach { $0.releaseAll() } // releases may have gone by unseen
            return Unmanaged.passUnretained(event)
        }
        guard let v = focused, let e = NSEvent(cgEvent: event), v.handleKey(e) else {
            return Unmanaged.passUnretained(event)
        }
        return nil
    }
}
