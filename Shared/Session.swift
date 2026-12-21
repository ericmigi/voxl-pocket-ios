import AVFoundation
#if canImport(UIKit)
import UIKit
typealias PlatformImage = UIImage
#else
import AppKit
typealias PlatformImage = NSImage
#endif

/// The system pasteboard, for both platforms. macOS posts no change notification, so it's
/// read on activation and before a paste instead.
enum Clipboard {
    #if canImport(UIKit)
    static var changeCount: Int { UIPasteboard.general.changeCount }
    static var string: String? { UIPasteboard.general.hasStrings ? UIPasteboard.general.string : nil }
    static var png: Data? { UIPasteboard.general.hasImages ? UIPasteboard.general.image?.pngData() : nil }
    static func set(string: String) { UIPasteboard.general.string = string }
    static func set(image: PlatformImage) { UIPasteboard.general.image = image }
    static let notifications = [UIPasteboard.changedNotification, UIApplication.didBecomeActiveNotification]
    #else
    static var changeCount: Int { NSPasteboard.general.changeCount }
    static var string: String? { NSPasteboard.general.string(forType: .string) }
    static var png: Data? {
        let pb = NSPasteboard.general
        if let d = pb.data(forType: .png) { return d }
        guard let tiff = pb.data(forType: .tiff), let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
    static func set(string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
    static func set(image: PlatformImage) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }
    static let notifications = [NSApplication.didBecomeActiveNotification]
    #endif
}

/// One horizontal band of the desktop with its own H.264 stream (port of web/src/worker.ts).
final class Stripe {
    let layer = AVSampleBufferDisplayLayer()
    var waitingKey = true
    private var format: CMVideoFormatDescription?

    init(y: Int, height: Int, width: Int) {
        layer.frame = CGRect(x: 0, y: y, width: width, height: height)
        layer.videoGravity = .resize
    }

    func reset() {
        waitingKey = true
        format = nil
        layer.sampleBufferRenderer.flush(removingDisplayedImage: false, completionHandler: nil)
    }

    /// Decodes one Annex-B access unit. Returns false when the decoder needs a keyframe.
    func decode(_ data: Data) -> Bool {
        var sps: Data?, pps: Data?
        var avcc = Data(capacity: data.count + 16)
        for nal in Stripe.nals(data) {
            switch nal.first! & 0x1f {
            case 7: sps = nal
            case 8: pps = nal
            case 9: break // access unit delimiter
            default:
                var n = UInt32(nal.count).bigEndian
                avcc.append(Data(bytes: &n, count: 4))
                avcc.append(nal)
            }
        }
        if let sps, let pps { format = Stripe.makeFormat(sps, pps) ?? format }
        guard let format, !avcc.isEmpty, let sb = Stripe.sample(avcc, format) else { return avcc.isEmpty }
        let r = layer.sampleBufferRenderer
        if r.status == .failed || r.requiresFlushToResumeDecoding { reset(); return false }
        r.enqueue(sb)
        return true
    }

    static func nals(_ d: Data) -> [Data] {
        var out: [Data] = []
        d.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            let n = b.count
            var i = 0, start = -1
            while i + 2 < n {
                if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                    if start >= 0 {
                        var end = i
                        while end > start, b[end - 1] == 0 { end -= 1 } // 4-byte start code / trailing zeros
                        if end > start { out.append(d.subdata(in: d.startIndex + start ..< d.startIndex + end)) }
                    }
                    i += 3
                    start = i
                } else { i += 1 }
            }
            if start >= 0, start < n { out.append(d.subdata(in: d.startIndex + start ..< d.startIndex + n)) }
        }
        return out
    }

    static func makeFormat(_ sps: Data, _ pps: Data) -> CMVideoFormatDescription? {
        var fmt: CMVideoFormatDescription?
        sps.withUnsafeBytes { s in
            pps.withUnsafeBytes { p in
                let ptrs = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
                _ = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2, parameterSetPointers: ptrs,
                    parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
            }
        }
        return fmt
    }

    static func sample(_ avcc: Data, _ format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: avcc.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: avcc.count,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block else { return nil }
        avcc.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count) }
        var sb: CMSampleBuffer?
        var size = avcc.count
        guard CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
            sampleSizeArray: &size, sampleBufferOut: &sb) == noErr, let sb else { return nil }
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary] {
            atts.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        return sb
    }
}

/// A window the host can stream on its own (window mode).
/// A display the host can stream (`displays.available` in the hello).
struct RemoteDisplay {
    let id: Int
    let name: String
}

struct RemoteWindow {
    let id: UInt64
    let app: String
    let title: String
    let thumb: PlatformImage?
}

protocol SessionDelegate: AnyObject {
    /// `displays`/`display`: the displays the host can stream and the id of the one shown.
    /// `windowScale`: set when the host can stream single windows; `window`: the one streamed (0: none).
    func sessionHello(width: Int, height: Int, stripes: [Stripe], resizeScale: Double?, displays: [RemoteDisplay], display: Int,
                      windowScale: Double?, window: UInt64)
    /// The host's windows, answering `wl`.
    func sessionWindows(_ list: [RemoteWindow], current: UInt64)
    /// The host speaker's volume (0-100, nil: it has none), answering `vl`/`vs`/`vm`.
    func sessionVolume(level: Int?, muted: Bool)
    func sessionCursor(_ image: CGImage?, hotspot: CGPoint)
    func sessionState(_ text: String?)
    /// The host refused the saved password, which is now forgotten.
    func sessionAuthFailed()
}

/// WebSocket connection to the voxl host. All callbacks arrive on the main queue.
// ponytail: decoding runs on the main queue; move to a serial queue if the UI stutters at 60fps.
final class Session: NSObject, URLSessionWebSocketDelegate {
    weak var delegate: SessionDelegate?
    /// Set to hear the host's sound: each 10 ms Opus packet (48 kHz stereo).
    var audio: ((Data) -> Void)?
    let host: Host
    private(set) var connected = false
    /// The host can report and set its speaker volume (`volume` in the hello).
    private(set) var hasVolume = false
    /// The host can show Mission Control (`overview` in the hello).
    private(set) var hasOverview = false
    /// This connection got its hello (a `close` before it means the host turned us away).
    private var greeted = false
    private var task: URLSessionWebSocketTask?
    private var stripes: [Stripe] = []
    private var pending: [UInt32: Int] = [:] // frame id -> parts still to arrive
    private var lastKeyRequest = Date.distantPast
    private var keyRetryQueued = false
    private var stopped = true
    private lazy var urlSession = URLSession(configuration: .default, delegate: self, delegateQueue: .main)

    /// Pasteboard generation already in sync with a host (set or sent by us). Kept across
    /// launches, so a copy made before connecting is sent, but an old one isn't re-sent.
    /// changeCount restarts at boot, so the saved one only counts for the same boot.
    private var pasteSeen: Int {
        get {
            let d = UserDefaults.standard
            return d.string(forKey: "pasteBoot:" + host.url) == Session.boot ? d.integer(forKey: "pasteSynced:" + host.url) : -1
        }
        set {
            UserDefaults.standard.set(Session.boot, forKey: "pasteBoot:" + host.url)
            UserDefaults.standard.set(newValue, forKey: "pasteSynced:" + host.url)
        }
    }

    private static let boot: String = {
        var tv = timeval(), size = MemoryLayout<timeval>.size
        sysctlbyname("kern.boottime", &tv, &size, nil, 0)
        return "\(tv.tv_sec)"
    }()
    private var observers: [NSObjectProtocol] = []

    init(host: Host) {
        self.host = host
        super.init()
        let nc = NotificationCenter.default
        for name in Clipboard.notifications {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.sendPasteboard()
            })
        }
    }

    /// Sends the iPad's pasteboard to the host if it changed since we last synced. Only
    /// then is it read, so iOS asks for paste permission only when there is something new.
    func sendPasteboard() {
        let gen = Clipboard.changeCount
        guard connected, let task, gen != pasteSeen else { return }
        let msg: URLSessionWebSocketTask.Message
        if let s = Clipboard.string, !s.isEmpty {
            msg = .string("c,\(s)")
        } else if let png = Clipboard.png, png.count < 15 << 20 {
            msg = .data(Data([0x11]) + png)
        } else {
            return
        }
        // Marked synced only once sent, so a failed send is retried on the next V.
        task.send(msg) { [weak self] err in
            guard err == nil else { return }
            DispatchQueue.main.async { self?.pasteSeen = gen }
        }
    }

    func start() {
        stopped = false
        let pw = Hosts.password(for: host.url)
        guard task == nil, let url = URL(string: host.url), let pw else {
            if pw == nil { delegate?.sessionState("No password saved") }
            return
        }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(pw)", forHTTPHeaderField: "Authorization")
        let t = urlSession.webSocketTask(with: req)
        t.maximumMessageSize = 64 << 20
        task = t
        delegate?.sessionState("Connecting…")
        t.resume()
        receive(t)
    }

    func stop() {
        stopped = true
        task?.cancel(with: .goingAway, reason: nil)
        dropped(retry: false)
    }

    /// Ends the session for good; URLSession keeps its delegate (this object) alive until invalidated.
    func close() {
        stop()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        urlSession.invalidateAndCancel()
    }

    /// Returns whether the message was queued (false while disconnected).
    @discardableResult
    func send(_ s: String) -> Bool {
        guard connected, let task else { return false }
        task.send(.string(s)) { _ in }
        return true
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self, t === self.task else { return }
            switch result {
            case .failure:
                if let r = t.response as? HTTPURLResponse, r.statusCode == 401 || r.statusCode == 403 {
                    // Forget the password so the host list asks for it again.
                    Hosts.setPassword(nil, for: self.host.url)
                    self.stop()
                    self.delegate?.sessionState("Wrong password")
                    self.delegate?.sessionAuthFailed()
                } else {
                    self.dropped(retry: true)
                }
            case .success(.data(let d)): self.binary(d); self.receive(t)
            case .success(.string(let s)): self.text(s); self.receive(t)
            case .success: self.receive(t)
            }
        }
    }

    private func dropped(retry: Bool) {
        task = nil
        greeted = false
        connected = false
        pending.removeAll()
        stripes.forEach { $0.reset() }
        guard retry, !stopped else { return }
        delegate?.sessionState("Reconnecting…")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            if let self, !self.stopped { self.start() }
        }
    }

    func urlSession(_ s: URLSession, webSocketTask t: URLSessionWebSocketTask, didOpenWithProtocol p: String?) {
        guard t === task else { return }
        connected = true
        send("v,1")
        send(audio == nil ? "au,0" : "au,1")
    }

    func urlSession(_ s: URLSession, webSocketTask t: URLSessionWebSocketTask, didCloseWith code: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        if t === task { dropped(retry: true) }
    }

    private func text(_ s: String) {
        guard let j = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any],
              let type = j["t"] as? String else { return }
        switch type {
        case "hello":
            let first = !greeted // the host sends a new hello after every resize
            greeted = true
            let w = j["w"] as? Int ?? 0, h = j["h"] as? Int ?? 0
            let bands = (j["stripes"] as? [[Int]]) ?? [[0, h]]
            stripes.forEach { $0.layer.removeFromSuperlayer() }
            stripes = bands.map { Stripe(y: $0[0], height: $0[1], width: w) }
            pending.removeAll()
            let scale = (j["resize"] as? [String: Any])?["scale"] as? Double
            let ds = j["displays"] as? [String: Any]
            let displays = (ds?["available"] as? [[String: Any]] ?? []).compactMap { d in
                (d["id"] as? Int).map { RemoteDisplay(id: $0, name: d["name"] as? String ?? "Display") }
            }
            hasVolume = j["volume"] as? Bool ?? false
            hasOverview = j["overview"] as? Bool ?? false
            // The host's speaker stays muted while we're connected; the host puts it back after.
            if first, hasVolume { send("sm"); send("vl") }
            delegate?.sessionState(nil)
            delegate?.sessionHello(width: w, height: h, stripes: stripes, resizeScale: scale,
                                   displays: displays, display: ds?["selected"] as? Int ?? 0,
                                   windowScale: (j["windows"] as? [String: Any])?["scale"] as? Double,
                                   window: (j["window"] as? NSNumber)?.uint64Value ?? 0)
            sendPasteboard() // anything copied on the iPad while disconnected
        case "volume":
            delegate?.sessionVolume(level: j["level"] as? Int, muted: j["muted"] as? Bool ?? false)
        case "windows":
            let list = (j["list"] as? [[String: Any]] ?? []).compactMap { w -> RemoteWindow? in
                guard let id = (w["id"] as? NSNumber)?.uint64Value else { return nil }
                // "data:image/png;base64,..."
                let thumb = (w["thumb"] as? String)?.split(separator: ",", maxSplits: 1).last
                    .flatMap { Data(base64Encoded: String($0)) }.flatMap(PlatformImage.init(data:))
                return RemoteWindow(id: id, app: w["app"] as? String ?? "", title: w["title"] as? String ?? "", thumb: thumb)
            }
            delegate?.sessionWindows(list, current: (j["window"] as? NSNumber)?.uint64Value ?? 0)
        case "ping":
            if let v = j["s"] { send("po,\(v)") }
        case "clip":
            if let d = j["d"] as? String {
                Clipboard.set(string: d)
                pasteSeen = Clipboard.changeCount
            }
        case "close":
            // The host switched display: connect again for its new geometry. Before the
            // hello it's a refusal, so don't keep knocking.
            if greeted {
                task?.cancel(with: .goingAway, reason: nil)
                dropped(retry: true)
            } else {
                stop()
                delegate?.sessionState("Closed by host. Tap to reconnect.")
            }
        default: break
        }
    }

    private func binary(_ d: Data) {
        let b = [UInt8](d.prefix(16))
        guard let kind = b.first else { return }
        if kind == 0x01, b.count == 16 {
            let key = b[1] & 1 == 1
            let frame = UInt32(b[2]) << 24 | UInt32(b[3]) << 16 | UInt32(b[4]) << 8 | UInt32(b[5])
            let idx = Int(b[10]), parts = max(Int(b[12]), 1)
            if idx < stripes.count {
                let st = stripes[idx]
                if key { st.waitingKey = false }
                if !st.waitingKey, !st.decode(d.dropFirst(16)) { st.waitingKey = true }
                if st.waitingKey { requestKeyframe() }
            }
            // A frame is acked once every stripe part arrived, decoded or not (same as the web worker).
            let left = (pending[frame] ?? parts) - 1
            if left <= 0 { pending[frame] = nil; send("a,\(frame)") } else { pending[frame] = left }
        } else if kind == 0x02, d.count > 1 {
            audio?(d.dropFirst()) // one 10 ms Opus packet of the host's sound
        } else if kind == 0x04, d.count > 1, let img = PlatformImage(data: d.dropFirst()) {
            // Image copied on the host.
            Clipboard.set(image: img)
            pasteSeen = Clipboard.changeCount
        } else if kind == 0x03, d.count >= 14 {
            let u16 = { (o: Int) in Int(b[o]) << 8 | Int(b[o + 1]) }
            let w = u16(2), h = u16(4)
            let px = d.dropFirst(14)
            guard w > 0, h > 0, px.count >= w * h * 4,
                  let provider = CGDataProvider(data: Data(px.prefix(w * h * 4)) as CFData),
                  let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { delegate?.sessionCursor(nil, hotspot: .zero); return }
            delegate?.sessionCursor(img, hotspot: CGPoint(x: u16(6), y: u16(8)))
        }
    }

    /// Asks the host for keyframes, at most every 500 ms. A request inside that window is
    /// sent when it ends, so a stripe that only became ready meanwhile is not left blank
    /// on a desktop that never changes.
    private func requestKeyframe() {
        let wait = 0.5 - Date().timeIntervalSince(lastKeyRequest)
        if wait > 0 {
            if !keyRetryQueued {
                keyRetryQueued = true
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                    guard let self else { return }
                    self.keyRetryQueued = false
                    if self.stripes.contains(where: { $0.waitingKey }) { self.requestKeyframe() }
                }
            }
            return
        }
        lastKeyRequest = Date()
        send("kf")
    }
}
