import AVFoundation
import Accelerate
import Combine

/// The only owner of the microphone. Publishes a level and fans buffers out to consumers.
/// Audio calls can block for seconds (Bluetooth, permission checks), so they all run on `queue`.
final class AudioMonitor: ObservableObject {
    enum Consumer: Hashable { case questions, live }

    @Published private(set) var level: Float = 0
    @Published private(set) var isRunning = false

    private let queue = DispatchQueue(label: "app.autobots.mic", qos: .userInitiated)
    // Only touched on `queue`:
    private var engine: AVAudioEngine?
    private var wanted = false
    private var retries = 0
    private var configObserver: NSObjectProtocol?
    private var player: AVAudioPlayerNode?
    private var echoOff = false
    private static let voice = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!

    /// Takes the Mac's own sound out of the mic, so the voice doesn't hear itself.
    var cancelsEcho = false {
        didSet {
            guard cancelsEcho != oldValue else { return }
            let on = cancelsEcho
            queue.async {
                self.echoOff = on
                guard self.engine != nil else { return }
                self.stop()
                self.start()
            }
        }
    }

    /// Plays 24 kHz 16-bit samples right after what is already playing.
    func play(_ pcm: Data) {
        queue.async {
            let count = pcm.count / 2
            guard let player = self.player, self.engine?.isRunning == true, count > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: Self.voice, frameCapacity: AVAudioFrameCount(count)), let out = buffer.floatChannelData?[0] else { return }
            buffer.frameLength = AVAudioFrameCount(count)
            pcm.withUnsafeBytes { raw in
                for i in 0..<count { out[i] = Float(raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)) / 32768 }
            }
            player.scheduleBuffer(buffer)
            if !player.isPlaying { player.play() }
        }
    }

    /// Cuts the voice off.
    func hush() { queue.async { self.player?.stop() } }

    private let lock = NSLock()
    private var handlers: [Consumer: (AVAudioPCMBuffer, Float) -> Void] = [:]

    /// Adding the first consumer starts the mic; removing the last one stops it.
    func setHandler(_ consumer: Consumer, _ handler: ((AVAudioPCMBuffer, Float) -> Void)?) {
        lock.lock()
        handlers[consumer] = handler
        let any = !handlers.isEmpty
        lock.unlock()
        queue.async {
            self.wanted = any
            if any {
                self.retries = 0
                self.start()
            } else {
                self.stop()
            }
        }
    }

    private func start() {
        guard wanted, engine == nil else { return }
        // A fresh engine picks up whatever input device is current.
        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        if echoOff {
            do {
                try input.setVoiceProcessingEnabled(true)
                // Other sound, such as a call, stays as loud as it can.
                input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            } catch { NSLog("Autobots: no echo cancelling: \(error)") }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            stop()
            return retry()
        }

        var smoothed: Float = 0
        var lastPublish = CFAbsoluteTimeGetCurrent()
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            #if DEBUG
            if self.injecting { return }
            #endif
            let rms = Self.rms(buffer)
            smoothed = smoothed * 0.6 + rms * 0.4
            self.lock.lock()
            let targets = Array(self.handlers.values)
            self.lock.unlock()
            if !targets.isEmpty, let copy = buffer.format.channelCount > 2 ? Self.first(buffer) : Self.copy(buffer) {
                targets.forEach { $0(copy, rms) }
            }
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastPublish > 0.05 {
                lastPublish = now
                let value = smoothed
                DispatchQueue.main.async { if self.isRunning { self.level = value } }
            }
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            // Headphones plugged in, input device changed, …
            self?.queue.async {
                self?.stop()
                self?.retry()
            }
        }
        do {
            if echoOff {
                let player = AVAudioPlayerNode()
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: Self.voice)
                self.player = player
            }
            engine.prepare()
            try engine.start()
            retries = 0
            DispatchQueue.main.async { self.isRunning = true }
        } catch {
            NSLog("Autobots: mic start failed: \(error)")
            stop()
            retry()
        }
    }

    #if DEBUG
    /// Test hook: feed a recording instead of the mic.
    var injecting = false
    func inject(_ buffer: AVAudioPCMBuffer) {
        let rms = Self.rms(buffer)
        lock.lock(); let targets = Array(handlers.values); lock.unlock()
        targets.forEach { $0(buffer, rms) }
        level = level * 0.6 + rms * 0.4
    }
    #endif

    private func retry() {
        guard wanted, retries < 8 else { return }
        retries += 1
        queue.asyncAfter(deadline: .now() + min(0.4 * Double(retries), 3)) { [weak self] in
            self?.start()
        }
    }

    private func stop() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        player = nil
        DispatchQueue.main.async {
            self.isRunning = false
            self.level = 0
        }
    }

    static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData?[0] else { return 0 }
        var value: Float = 0
        vDSP_rmsqv(data, 1, &value, vDSP_Length(buffer.frameLength))
        return value
    }

    /// Echo cancelling gives many channels; the first one is your voice.
    private static func first(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: buffer.format.sampleRate, channels: 1), let from = buffer.floatChannelData,
              let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength), let to = copy.floatChannelData else { return nil }
        copy.frameLength = buffer.frameLength
        memcpy(to[0], from[0], Int(buffer.frameLength) * MemoryLayout<Float>.size)
        return copy
    }

    private static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        copy.frameLength = buffer.frameLength
        let from = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let to = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (a, b) in zip(from, to) {
            guard let src = a.mData, let dst = b.mData else { return nil }
            memcpy(dst, src, Int(min(a.mDataByteSize, b.mDataByteSize)))
        }
        return copy
    }
}
