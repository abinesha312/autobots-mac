import AVFoundation
import CoreGraphics
import ScreenCaptureKit

/// Sound playing on this Mac (calls, videos), without our own. Needs Screen Recording permission.
final class SystemAudioCapture: NSObject, ObservableObject, SCStreamOutput, SCStreamDelegate {
    enum Status: Equatable { case off, starting, running, needsPermission, failed }

    /// Main thread only.
    @Published private(set) var status: Status = .off
    /// Called on the audio queue.
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?

    private let queue = DispatchQueue(label: "app.autobots.system-audio", qos: .userInitiated)
    private var stream: SCStream?
    private var wanted = false
    /// Bumped on start and stop so late callbacks are ignored.
    private var generation = 0
    private var failures = 0

    func start() {
        guard !wanted else { return }
        wanted = true
        failures = 0
        open()
    }

    func stop() {
        wanted = false
        close()
        status = .off
    }

    /// Only from a click: may bring up the system prompt.
    func requestPermission() {
        if CGRequestScreenCaptureAccess() {
            if wanted { open() } else { start() }
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private func close() {
        generation += 1
        let old = stream
        stream = nil
        old?.stopCapture { _ in }
    }

    private func open() {
        close()
        guard CGPreflightScreenCaptureAccess() else { return status = .needsPermission }
        status = .starting
        let current = generation
        Task { @MainActor [weak self] in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let self, self.wanted, current == self.generation, let display = content.displays.first else { return }
                let config = SCStreamConfiguration()
                config.capturesAudio = true
                config.excludesCurrentProcessAudio = true
                config.sampleRate = 48_000
                config.channelCount = 1
                // A stream always carries video; keep it as close to nothing as allowed.
                config.width = 2
                config.height = 2
                config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                config.showsCursor = false
                let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: self)
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.queue)
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
                self.stream = stream
                try await stream.startCapture()
                guard current == self.generation else { return }
                self.failures = 0
                self.status = .running
            } catch {
                NSLog("Autobots: system audio failed: \(error)")
                self?.failed(current)
            }
        }
    }

    private func failed(_ from: Int) {
        guard wanted, from == generation else { return }
        close()
        failures += 1
        status = .failed
        let current = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + min(pow(2, Double(failures)), 30)) { [weak self] in
            guard let self, self.wanted, current == self.generation else { return }
            self.open()
        }
    }

    // Displays unplugged, sleep, permission withdrawn, …
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.stream === stream else { return }
            self.failed(self.generation)
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sample.isValid, let description = sample.formatDescription else { return }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let frames = AVAudioFrameCount(sample.numSamples)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames),
                                                           into: buffer.mutableAudioBufferList) == noErr else { return }
        onBuffer?(buffer)
    }
}
