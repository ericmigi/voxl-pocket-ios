import AVFoundation

/// Plays the host's sound: 10 ms Opus packets (48 kHz stereo) decoded by AudioToolbox.
/// Playback starts with 40 ms in hand, and again after running dry (a late network), so
/// a gap is one pause, not crackle; a backlog over 150 ms (a burst) is dropped to keep
/// the delay down. Called on the main queue.
final class AudioPlayer {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let pcm = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    private let converter: AVAudioConverter
    private let opus: AVAudioFormat
    private let lock = NSLock()
    private var queued = 0 // scheduled, not yet played (completions arrive on an audio thread)
    private var gen = 0 // bumped on restart: completions of flushed buffers don't count
    private var waiting: [AVAudioPCMBuffer] = [] // held until there's enough to start
    private var observer: NSObjectProtocol?
    private static let start = 4, most = 15

    init?() {
        var d = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
                                            mBytesPerPacket: 0, mFramesPerPacket: 480, mBytesPerFrame: 0,
                                            mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        guard let opus = AVAudioFormat(streamDescription: &d), let c = AVAudioConverter(from: opus, to: pcm) else { return nil }
        self.opus = opus
        converter = c
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: pcm)
        guard (try? engine.start()) != nil else { return nil }
        player.play()
        // A new output (headphones, AirPods) or sleep stops the engine: start it again.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                          queue: .main) { [weak self] _ in self?.restart() }
    }

    var volume: Float {
        get { player.volume }
        set { player.volume = newValue }
    }

    /// Stops for good, on the main queue (not in a completion, which would deadlock).
    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        player.stop()
        engine.stop()
    }

    private func restart() {
        player.stop()
        lock.lock(); gen &+= 1; queued = 0; lock.unlock()
        waiting.removeAll()
        guard (try? engine.start()) != nil else { return }
        player.play()
    }

    func play(_ packet: Data) {
        guard engine.isRunning else { return }
        lock.lock()
        let n = queued
        lock.unlock()
        if n + waiting.count >= AudioPlayer.most { return }
        guard let out = decode(packet) else { return }
        if n == 0 {
            // Dry: gather a few before playing, so a late packet doesn't make it crackle.
            waiting.append(out)
            guard waiting.count >= AudioPlayer.start else { return }
            let batch = waiting
            waiting.removeAll()
            batch.forEach(schedule)
        } else {
            schedule(out)
        }
    }

    private func schedule(_ b: AVAudioPCMBuffer) {
        lock.lock(); queued += 1; let g = gen; lock.unlock()
        player.scheduleBuffer(b) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if self.gen == g, self.queued > 0 { self.queued -= 1 }
            self.lock.unlock()
        }
    }

    private func decode(_ packet: Data) -> AVAudioPCMBuffer? {
        guard !packet.isEmpty else { return nil }
        let input = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
        input.byteLength = UInt32(packet.count)
        input.packetCount = 1
        input.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                                    mDataByteSize: UInt32(packet.count))
        guard let out = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 960) else { return nil }
        var fed = false
        var err: NSError?
        let status = converter.convert(to: out, error: &err) { _, s in
            if fed { s.pointee = .noDataNow; return nil }
            fed = true
            s.pointee = .haveData
            return input
        }
        return status == .error || out.frameLength == 0 ? nil : out
    }
}
