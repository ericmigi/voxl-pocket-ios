import AppKit
import Combine

/// One connection to a host, driving its window: the session, what the toolbar shows,
/// and the desktop's size following the window.
final class RemoteController: NSObject, ObservableObject, SessionDelegate {
    let host: Host
    let session: Session
    let view = RemoteView()
    @Published private(set) var status: String? = "Connecting…"
    @Published private(set) var needsPassword = false
    @Published private(set) var displays: [RemoteDisplay] = []
    @Published private(set) var display = 0
    @Published private(set) var window: UInt64 = 0
    @Published private(set) var canPickWindow = false
    @Published private(set) var canResize = false
    @Published private(set) var hasOverview = false
    @Published private(set) var windows: [RemoteWindow]?
    @Published var picking = false
    /// Resize the host's display to this window (desktop mode; a streamed window always fits).
    @Published var fitDisplay: Bool {
        didSet {
            UserDefaults.standard.set(fitDisplay, forKey: "fit:" + host.url)
            if fitDisplay { lastSz = "" }
            viewResized(now: true)
        }
    }
    @Published var audioOn: Bool {
        didSet { UserDefaults.standard.set(audioOn, forKey: "audio"); setAudio() }
    }
    @Published var volume: Double {
        didSet { UserDefaults.standard.set(volume, forKey: "volume"); player?.volume = Float(volume) }
    }
    private var player: AudioPlayer?
    private var lastSz = ""
    private var ownSize: [Int: String] = [:] // each display's size before we changed it
    private var resized = Set<Int>() // displays we resized, to put back
    private var resizeTimer: Timer?

    var connected: Bool { status == nil }

    init(host: Host) {
        self.host = host
        session = Session(host: host)
        let d = UserDefaults.standard
        fitDisplay = d.bool(forKey: "fit:" + host.url)
        audioOn = d.object(forKey: "audio") as? Bool ?? true
        volume = d.object(forKey: "volume") as? Double ?? 1
        super.init()
        view.controller = self
        session.delegate = self
        setAudio()
        session.start()
    }

    func close() {
        resizeTimer?.invalidate()
        resizeTimer = nil
        session.delegate = nil
        session.audio = nil
        view.releaseAll()
        // The display's own size back (the host also puts it back once nobody watches).
        if window == 0, resized.contains(display), let own = ownSize[display] { session.send("sz,\(own)") }
        player?.stop()
        player = nil
        let s = session
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { s.close() } // let the last messages go
    }

    private func setAudio() {
        if audioOn, player == nil { player = AudioPlayer(); player?.volume = Float(volume) }
        if !audioOn { player?.stop(); player = nil }
        session.audio = player.map { p in { p.play($0) } }
        session.send(player == nil ? "au,0" : "au,1")
    }

    func retry(password: String?) {
        if let password, !password.isEmpty { Hosts.setPassword(password, for: host.url) }
        needsPassword = false
        session.start()
    }

    // MARK: SessionDelegate

    func sessionHello(width: Int, height: Int, stripes: [Stripe], resizeScale: Double?, displays: [RemoteDisplay], display: Int,
                      windowScale: Double?, window: UInt64) {
        let switched = window != self.window || display != self.display
        self.window = window
        self.display = display
        self.displays = window == 0 ? displays : []
        canPickWindow = windowScale != nil
        canResize = resizeScale != nil
        hasOverview = session.hasOverview
        if window == 0, ownSize[display] == nil { ownSize[display] = "\(width),\(height)" }
        // Not on every hello: a host that can't take the exact size would be asked forever.
        if switched { lastSz = "" }
        view.show(width: width, height: height, stripes: stripes)
        viewResized(now: true)
        if let w = view.window, w.isKeyWindow, w.attachedSheet == nil, !(w.firstResponder is NSTextView) {
            w.makeFirstResponder(view)
        }
    }

    func sessionWindows(_ list: [RemoteWindow], current: UInt64) { windows = list }
    func sessionVolume(level: Int?, muted: Bool) {}
    func sessionCursor(_ image: CGImage?, hotspot: CGPoint) { view.setCursor(image, hotspot: hotspot) }
    func sessionState(_ text: String?) {
        status = text
        if text != nil {
            view.forgetHeld()
            lastSz = "" // a new connection gets asked again
        }
        if text == "No password saved" { needsPassword = true }
    }
    func sessionAuthFailed() { needsPassword = true }

    // MARK: size

    /// The host's display (when fitting) or streamed window takes this window's size in
    /// screen pixels, so every host pixel is one pixel here.
    func viewResized(now: Bool = false) {
        resizeTimer?.invalidate()
        if now { sendResize(); return }
        resizeTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in self?.sendResize() }
    }

    private func sendResize() {
        guard connected, !view.inLiveResize || window != 0 else { return }
        let b = view.bounds.size, k = view.backing
        guard b.width > 50, b.height > 50 else { return }
        let key: String
        if window != 0 {
            key = "\(Int(b.width * k)),\(Int(b.height * k))"
        } else if canResize, fitDisplay {
            key = "\(Int(b.width * k) & ~1),\(Int(b.height * k) & ~1)"
        } else if canResize, resized.contains(display), let own = ownSize[display] {
            // Fitting turned off: the display's own size back.
            if session.send("sz,\(own)") { resized.remove(display); lastSz = own }
            return
        } else {
            return
        }
        guard key != lastSz, session.send("sz,\(key)") else { return }
        lastSz = key
        if window == 0 { resized.insert(display) }
    }

    /// Sizes the window so the desktop shows pixel for pixel (as far as the screen allows).
    func actualSize() {
        guard let w = view.window, view.W > 0 else { return }
        let k = view.backing
        var size = NSSize(width: view.W / k, height: view.H / k)
        if let screen = w.screen?.visibleFrame.size {
            let chrome = w.frame.height - w.contentLayoutRect.height
            size.width = min(size.width, screen.width)
            size.height = min(size.height, screen.height - chrome)
        }
        w.setContentSize(size)
    }

    // MARK: commands

    func listWindows() { windows = nil; session.send("wl") }
    func pick(window id: UInt64) { lastSz = ""; session.send("wn,\(id)") }
    func pick(display id: Int) { if id != display { session.send("ds,\(id)") } }
    func missionControl() {
        if window != 0, session.send("wn,0") { resizeTimer?.invalidate() } // sized for the window
        session.send("mc")
    }
}
