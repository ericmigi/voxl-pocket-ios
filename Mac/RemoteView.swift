import AppKit
import AVFoundation

/// The host's desktop: its video stripes scaled to fit, with the pointer and keyboard sent
/// to the host. Top-left origin, like the desktop's pixels.
final class RemoteView: NSView {
    weak var controller: RemoteController?
    private let desk = CALayer()
    /// Desktop size in pixels (from the hello).
    private(set) var W: CGFloat = 0, H: CGFloat = 0
    private var lastMove = ""
    private var scrollAcc = CGPoint.zero
    private var heldKeys: [UInt16: Int] = [:]
    private var heldButtons = Set<Int>()
    /// ⌃⌘Tab is pressing the host's ⌘ (its app switcher) until ⌘ comes up here.
    private var switcherCmd = false
    /// This Mac's own ⌘Tab switcher is up: its keys, and the ⌘ release, are macOS's.
    private var localSwitcher = false
    private var hostCursor: NSCursor = .arrow
    private var cursorSource: (CGImage, CGPoint)?
    private var cursorFit: CGFloat = 0

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        desk.anchorPoint = .zero
        desk.isGeometryFlipped = false
        layer?.addSublayer(desk)
        KeyCapture.shared.register(self)
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: video

    func show(width: Int, height: Int, stripes: [Stripe]) {
        W = CGFloat(width); H = CGFloat(height)
        desk.sublayers?.forEach { $0.removeFromSuperlayer() }
        for s in stripes { desk.addSublayer(s.layer) }
        needsLayout = true
        updateCursor()
    }

    /// Points per desktop pixel. One desktop pixel per screen pixel when that nearly fits
    /// (sharpest), else the whole desktop fitted to the view.
    var fit: CGFloat {
        guard W > 0, H > 0 else { return 1 }
        let stretch = min(bounds.width / W, bounds.height / H)
        let exact = 1 / backing
        return exact <= stretch && stretch / exact < 1.25 ? exact : stretch
    }

    var backing: CGFloat { window?.backingScaleFactor ?? 2 }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let s = fit
        desk.bounds = CGRect(x: 0, y: 0, width: W, height: H)
        desk.setAffineTransform(CGAffineTransform(scaleX: s, y: s))
        // The corner on a screen pixel, or even 1:1 blurs by half a pixel.
        let n = backing
        desk.position = CGPoint(x: (((bounds.width - W * s) / 2) * n).rounded() / n,
                                y: (((bounds.height - H * s) / 2) * n).rounded() / n)
        CATransaction.commit()
        if s != cursorFit { updateCursor() } // the pointer is drawn at the desktop's scale
        window?.invalidateCursorRects(for: self)
        controller?.viewResized()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
        updateCursor()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        controller?.viewResized(now: true)
    }

    private var deskRect: CGRect {
        let s = fit
        return CGRect(x: desk.position.x, y: desk.position.y, width: W * s, height: H * s)
    }

    private func toDesk(_ e: NSEvent) -> CGPoint {
        let p = convert(e.locationInWindow, from: nil), r = deskRect, s = fit
        return CGPoint(x: min(max((p.x - r.minX) / s, 0), W - 1), y: min(max((p.y - r.minY) / s, 0), H - 1))
    }

    // MARK: cursor

    /// The host's pointer shape becomes ours: it moves with no network delay.
    func setCursor(_ image: CGImage?, hotspot: CGPoint) {
        cursorSource = image.map { ($0, hotspot) }
        updateCursor()
    }

    private func updateCursor() {
        let s = fit
        cursorFit = s
        if let (img, hot) = cursorSource, W > 0, s > 0, bounds.width > 0 {
            let size = NSSize(width: CGFloat(img.width) * s, height: CGFloat(img.height) * s)
            hostCursor = NSCursor(image: NSImage(cgImage: img, size: size), hotSpot: NSPoint(x: hot.x * s, y: hot.y * s))
        } else {
            hostCursor = .arrow
        }
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        addCursorRect(deskRect, cursor: hostCursor)
    }

    // MARK: pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    private func move(_ e: NSEvent) {
        guard W > 0 else { return }
        let p = toDesk(e)
        let s = "m,\(Int(p.x.rounded())),\(Int(p.y.rounded()))"
        if s != lastMove { lastMove = s; send(s) }
    }

    private func button(_ e: NSEvent, _ b: Int, _ down: Bool) {
        move(e)
        if down { heldButtons.insert(b) } else if heldButtons.remove(b) == nil { return }
        send("b,\(b),\(down ? 1 : 0)")
    }

    /// AppKit button numbers to X11's: 2 is right, 3 middle; back and forward are 8, 9.
    private func x11(_ n: Int) -> Int { [0: 1, 1: 3, 2: 2, 3: 8, 4: 9][n] ?? n + 5 }

    override func mouseMoved(with e: NSEvent) { move(e) }
    override func mouseDragged(with e: NSEvent) { move(e) }
    override func rightMouseDragged(with e: NSEvent) { move(e) }
    override func otherMouseDragged(with e: NSEvent) { move(e) }
    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        // Ctrl-click stays a left click with Ctrl held, as on the host's own Mac.
        button(e, 1, true)
    }
    override func mouseUp(with e: NSEvent) { button(e, 1, false) }
    override func rightMouseDown(with e: NSEvent) { button(e, 3, true) }
    override func rightMouseUp(with e: NSEvent) { button(e, 3, false) }
    override func otherMouseDown(with e: NSEvent) { button(e, x11(e.buttonNumber), true) }
    override func otherMouseUp(with e: NSEvent) { button(e, x11(e.buttonNumber), false) }

    override func scrollWheel(with e: NSEvent) {
        move(e)
        if e.hasPreciseScrollingDeltas {
            // Trackpad: desktop pixels, smooth on the host.
            let per = 1 / fit
            scrollAcc.x -= e.scrollingDeltaX * per
            scrollAcc.y -= e.scrollingDeltaY * per
            guard abs(scrollAcc.x) >= 0.5 || abs(scrollAcc.y) >= 0.5 else { return }
            send(String(format: "sp,%.1f,%.1f", scrollAcc.x, scrollAcc.y))
            scrollAcc = .zero
        } else {
            // A wheel: whole clicks.
            let dx = -Int(e.scrollingDeltaX.rounded(.awayFromZero)), dy = -Int(e.scrollingDeltaY.rounded(.awayFromZero))
            if dx != 0 || dy != 0 { send("s,\(dx),\(dy)") }
        }
    }

    // MARK: keyboard

    /// Every key goes to the host, Cmd shortcuts too, except ⌘Tab (this Mac's app
    /// switcher) and ⌃⌘ ones: those are Voxl's own, ⌃⌘Tab being the host's ⌘Tab.
    /// Returns false to let AppKit (or macOS) have the event.
    func handleKey(_ e: NSEvent) -> Bool {
        guard window?.isKeyWindow == true, window?.firstResponder === self, controller?.connected == true else { return false }
        let local = e.modifierFlags.contains([.control, .command])
        // Any event without ⌘ ends both switchers, so a missed ⌘ release can't leave it held.
        if !e.modifierFlags.contains(.command) {
            localSwitcher = false
            if switcherCmd { key(0xffeb, false); switcherCmd = false }
        }
        if localSwitcher { return false }
        switch e.type {
        case .keyDown:
            if local || switcherCmd, e.keyCode == 48 { hostSwitcher(back: e.modifierFlags.contains(.shift)); return true }
            if local { releaseAll(); return false }
            // ⌘Tab stays this Mac's; leaving the app lets go of the host's ⌘.
            if e.keyCode == 48, e.modifierFlags.contains(.command) { releaseAll(); localSwitcher = true; return false }
            // A repeat sends what the first press did, so down and up always match; one
            // whose press we didn't send (held across a release) is dropped.
            let sym: Int
            if e.isARepeat {
                guard let held = heldKeys[e.keyCode] else { return true }
                sym = held
            } else {
                guard let s = KeyMap.keysym(e) else { return true }
                sym = s
                heldKeys[e.keyCode] = sym
            }
            // Something copied on this Mac goes to the host before Cmd+V reaches it.
            if sym == 0x76 || sym == 0x56 { controller?.session.sendPasteboard() }
            key(sym, true)
        case .keyUp:
            // A key whose press went to Voxl's menus has its release go there too.
            guard let sym = heldKeys.removeValue(forKey: e.keyCode) else { return false }
            key(sym, false)
        case .flagsChanged:
            guard let (sym, down) = KeyMap.modifier(e) else { return false }
            if sym == 0xffe5 { key(sym, true); key(sym, false); return true } // Caps Lock toggles
            if down {
                // Ctrl+Cmd starts one of Voxl's shortcuts: the host gets neither key.
                if local { if !switcherCmd { releaseAll() }; return false }
                heldKeys[e.keyCode] = sym
                key(sym, true)
            } else {
                guard heldKeys.removeValue(forKey: e.keyCode) != nil else { return false }
                key(sym, false)
            }
        default: return false
        }
        return true
    }

    private func key(_ sym: Int, _ down: Bool) { send("k,\(sym),\(down ? 1 : 0)") }

    /// ⌃⌘Tab: the host's ⌘ goes down and stays while ⌘ is held here, so each Tab moves
    /// along the host's app switcher (⇧ goes back) and letting go picks the app.
    private func hostSwitcher(back: Bool) {
        if !switcherCmd { key(0xffeb, true); switcherCmd = true }
        // ⇧ already held on the host stays as it is.
        let shift = back && !heldKeys.values.contains(where: { $0 == 0xffe1 || $0 == 0xffe2 })
        if shift { key(0xffe1, true) }
        key(0xff09, true); key(0xff09, false)
        if shift { key(0xffe1, false) }
    }

    /// Forgets what's held without telling the host (the connection dropped; the host
    /// lets go by itself).
    func forgetHeld() {
        switcherCmd = false
        localSwitcher = false
        heldKeys.removeAll()
        heldButtons.removeAll()
    }

    /// Lets go of everything on the host (focus left, so the ups won't come).
    func releaseAll() {
        localSwitcher = false
        guard !heldKeys.isEmpty || !heldButtons.isEmpty || switcherCmd else { return }
        switcherCmd = false
        heldKeys.removeAll()
        heldButtons.removeAll()
        send("r")
    }

    override func resignFirstResponder() -> Bool { releaseAll(); return true }

    // Key events arrive through KeyCapture's monitor; these are the leftovers.
    override func keyDown(with e: NSEvent) {}
    override func keyUp(with e: NSEvent) {}

    private func send(_ s: String) { controller?.session.send(s) }
}

/// macOS keys to the X11 keysyms the host takes.
enum KeyMap {
    private static let special: [UInt16: Int] = [
        36: 0xff0d, 76: 0xff8d, 53: 0xff1b, 51: 0xff08, 48: 0xff09, 49: 0x20, 117: 0xffff,
        115: 0xff50, 119: 0xff57, 116: 0xff55, 121: 0xff56, 114: 0xff63,
        123: 0xff51, 126: 0xff52, 124: 0xff53, 125: 0xff54,
        122: 0xffbe, 120: 0xffbf, 99: 0xffc0, 118: 0xffc1, 96: 0xffc2, 97: 0xffc3,
        98: 0xffc4, 100: 0xffc5, 101: 0xffc6, 109: 0xffc7, 103: 0xffc8, 111: 0xffc9, // F1-F12
        105: 0xffca, 107: 0xffcb, 113: 0xffcc, // F13-F15
    ]

    static func keysym(_ e: NSEvent) -> Int? {
        if let s = special[e.keyCode] { return s }
        // With Cmd, Ctrl or Option the host makes the character itself from the plain key.
        let mods = e.modifierFlags.intersection([.command, .control, .option])
        let text = mods.isEmpty ? e.characters : e.charactersIgnoringModifiers
        guard let u = text?.unicodeScalars.first, u.value >= 0x20, u.value != 0x7f else { return nil }
        return u.value < 0x100 ? Int(u.value) : 0x0100_0000 + Int(u.value)
    }

    /// keyCode -> (keysym, the device-dependent flag bit that says it's down).
    private static let modifiers: [UInt16: (Int, UInt)] = [
        56: (0xffe1, 0x02), 60: (0xffe2, 0x04), 59: (0xffe3, 0x01), 62: (0xffe4, 0x2000),
        58: (0xffe9, 0x20), 61: (0xffea, 0x40), 55: (0xffeb, 0x08), 54: (0xffec, 0x10),
    ]

    /// A modifier key that changed: its keysym and whether it's now down.
    static func modifier(_ e: NSEvent) -> (Int, Bool)? {
        if e.keyCode == 57 { return (0xffe5, true) }
        guard let (sym, bit) = modifiers[e.keyCode] else { return nil }
        return (sym, e.modifierFlags.rawValue & bit != 0)
    }
}
