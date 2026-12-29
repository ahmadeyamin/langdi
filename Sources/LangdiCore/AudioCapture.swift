import AVFoundation
import Foundation

public enum AudioCaptureError: LocalizedError, Sendable {
    case permissionDenied
    case noInputDevice
    case converterCreationFailed

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Microphone access is denied. Enable it in System Settings → Privacy & Security → Microphone."
        case .noInputDevice:
            "No active microphone input device was found."
        case .converterCreationFailed:
            "Failed to configure audio resampling to 16 kHz mono."
        }
    }
}

public final class AudioCapture: @unchecked Sendable {
    public typealias SamplesHandler = @Sendable (_ samples: [Float], _ rmsLevel: Float) -> Void
    public typealias ErrorHandler = @Sendable (_ error: Error) -> Void

    private let engine = AVAudioEngine()
    private let targetFormat: AVAudioFormat
    private let controlLock = NSLock()
    private let levelLock = NSLock()
    private let controlQueue = DispatchQueue(label: "com.langdi.audio.control", qos: .userInitiated)
    private var configObserver: NSObjectProtocol?
    private var activeSamplesHandler: SamplesHandler?
    private var activeErrorHandler: ErrorHandler?
    private var isRunning = false
    private var smoothedLevel: Float = 0

    /// Serial tap-side state owned exclusively by the CoreAudio tap callback queue.
    private final class TapConverterState: @unchecked Sendable {
        let targetFormat: AVAudioFormat
        var converter: AVAudioConverter?
        var monoFormat: AVAudioFormat?
        var inputSampleRate: Double = 0
        var inputChannels: AVAudioChannelCount = 0
        var requiresManualDownmix = false

        init(targetFormat: AVAudioFormat) {
            self.targetFormat = targetFormat
        }

        func configure(for inputFormat: AVAudioFormat) -> Bool {
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else { return false }
            inputSampleRate = inputFormat.sampleRate
            inputChannels = inputFormat.channelCount

            // For >2 channels (audio interfaces, 4ch MacBook arrays, aggregate devices),
            // AVAudioConverter often fails on discrete/unknown layouts. Downmix to mono Float32 first.
            if inputFormat.channelCount <= 2,
               let direct = AVAudioConverter(from: inputFormat, to: targetFormat) {
                converter = direct
                monoFormat = nil
                requiresManualDownmix = false
                return true
            }

            guard let mono = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: inputFormat.sampleRate,
                channels: 1,
                interleaved: false
            ),
            let monoConv = AVAudioConverter(from: mono, to: targetFormat) else {
                converter = nil
                monoFormat = nil
                requiresManualDownmix = false
                return false
            }

            converter = monoConv
            monoFormat = mono
            requiresManualDownmix = true
            return true
        }
    }

    public init() {
        self.targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!
    }

    deinit {
        stop()
    }

    public static func authorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    /// Starts audio capture on a dedicated `.userInitiated` queue so AUHAL / Bluetooth wake
    /// never blocks `@MainActor`.
    public func startAsync(
        onSamples: @escaping SamplesHandler,
        onError: ErrorHandler? = nil
    ) async throws {
        try await withCheckedThrowingContinuation { continuation in
            controlQueue.async {
                do {
                    try self.start(onSamples: onSamples, onError: onError)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func start(
        onSamples: @escaping SamplesHandler,
        onError: ErrorHandler? = nil
    ) throws {
        controlLock.lock()
        defer { controlLock.unlock() }
        if isRunning { return }

        guard Self.authorizationStatus() == .authorized else {
            throw AudioCaptureError.permissionDenied
        }

        activeSamplesHandler = onSamples
        activeErrorHandler = onError
        levelLock.withLock { smoothedLevel = 0 }

        do {
            try startEngineLocked(onSamples: onSamples)
            installConfigurationObserverLocked()
            isRunning = true
        } catch {
            cleanupEngineLocked()
            activeSamplesHandler = nil
            activeErrorHandler = nil
            throw error
        }
    }

    public func stop() {
        controlLock.lock()
        defer { controlLock.unlock() }
        guard isRunning else { return }
        isRunning = false
        removeConfigurationObserverLocked()
        activeSamplesHandler = nil
        activeErrorHandler = nil
        // NOTE: Tap callback only acquires `levelLock`, NEVER `controlLock`,
        // preventing any AB-BA deadlock with CoreAudio's synchronous `removeTap` / `stop`.
        cleanupEngineLocked()
        levelLock.withLock { smoothedLevel = 0 }
    }

    private func startEngineLocked(onSamples: @escaping SamplesHandler) throws {
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioCaptureError.noInputDevice
        }

        let tapState = TapConverterState(targetFormat: targetFormat)
        guard tapState.configure(for: inputFormat) else {
            throw AudioCaptureError.converterCreationFailed
        }

        inputNode.removeTap(onBus: 0)
        let bufferSize: AVAudioFrameCount = 1024

        // Passing `format: nil` avoids CoreAudio throwing if the hardware format shifts slightly.
        inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let samples = Self.convert(buffer: buffer, state: tapState)
            guard !samples.isEmpty else { return }

            let rms = Self.computeNormalizedLevel(samples)
            let level: Float = self.levelLock.withLock {
                // Fast attack, smoother release for responsive glow pill animation.
                if rms > self.smoothedLevel {
                    self.smoothedLevel = self.smoothedLevel * 0.35 + rms * 0.65
                } else {
                    self.smoothedLevel = self.smoothedLevel * 0.78 + rms * 0.22
                }
                return self.smoothedLevel
            }

            onSamples(samples, level)
        }

        engine.prepare()
        try engine.start()
    }

    private func cleanupEngineLocked() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engine.reset()
    }

    private func installConfigurationObserverLocked() {
        removeConfigurationObserverLocked()
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.controlQueue.async {
                self.handleConfigurationChange()
            }
        }
    }

    private func removeConfigurationObserverLocked() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
    }

    private func handleConfigurationChange() {
        controlLock.lock()
        guard isRunning, let samplesHandler = activeSamplesHandler else {
            controlLock.unlock()
            return
        }
        let errorHandler = activeErrorHandler
        cleanupEngineLocked()
        do {
            try startEngineLocked(onSamples: samplesHandler)
            controlLock.unlock()
        } catch {
            isRunning = false
            removeConfigurationObserverLocked()
            activeSamplesHandler = nil
            activeErrorHandler = nil
            cleanupEngineLocked()
            levelLock.withLock { smoothedLevel = 0 }
            controlLock.unlock()
            errorHandler?(error)
        }
    }

    private static func convert(
        buffer: AVAudioPCMBuffer,
        state: TapConverterState
    ) -> [Float] {
        guard buffer.frameLength > 0, buffer.format.sampleRate > 0, buffer.format.channelCount > 0 else {
            return []
        }

        if buffer.format.sampleRate != state.inputSampleRate ||
            buffer.format.channelCount != state.inputChannels ||
            state.converter == nil {
            guard state.configure(for: buffer.format) else { return [] }
        }

        let sourceBuffer: AVAudioPCMBuffer
        if state.requiresManualDownmix {
            guard let monoFormat = state.monoFormat,
                  let mono = downmixToMonoFloat(buffer, monoFormat: monoFormat) else {
                return []
            }
            sourceBuffer = mono
        } else {
            sourceBuffer = buffer
        }

        guard let converter = state.converter else { return [] }

        // Fast path: already 16 kHz mono non-interleaved Float32.
        if sourceBuffer.format.sampleRate == state.targetFormat.sampleRate,
           sourceBuffer.format.channelCount == 1,
           sourceBuffer.format.commonFormat == .pcmFormatFloat32,
           !sourceBuffer.format.isInterleaved,
           let channelData = sourceBuffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: channelData, count: Int(sourceBuffer.frameLength)))
        }

        let ratio = state.targetFormat.sampleRate / sourceBuffer.format.sampleRate
        guard ratio.isFinite, ratio > 0 else { return [] }
        let estimated = (Double(sourceBuffer.frameLength) * ratio).rounded(.up)
        guard estimated.isFinite, estimated > 0 else { return [] }
        let capacity = AVAudioFrameCount(min(estimated + 32, Double(UInt32.max - 64)))
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: state.targetFormat, frameCapacity: capacity) else {
            return []
        }

        final class InputState: @unchecked Sendable {
            var provided = false
            let buffer: AVAudioPCMBuffer
            init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        }
        let inputState = InputState(sourceBuffer)

        var error: NSError?
        let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if inputState.provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            inputState.provided = true
            outStatus.pointee = .haveData
            return inputState.buffer
        }

        guard status != .error, error == nil,
              let channelData = outputBuffer.floatChannelData?[0] else {
            return []
        }
        let count = Int(outputBuffer.frameLength)
        guard count > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: channelData, count: count))
    }

    private static func downmixToMonoFloat(
        _ buffer: AVAudioPCMBuffer,
        monoFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let frames = Int(buffer.frameLength)
        guard frames > 0,
              let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
              let dst = monoBuffer.floatChannelData?[0] else {
            return nil
        }
        monoBuffer.frameLength = buffer.frameLength

        let channels = Int(buffer.format.channelCount)
        if let floatChannels = buffer.floatChannelData {
            if buffer.format.isInterleaved {
                let interleaved = floatChannels[0]
                let scale = 1.0 / Float(channels)
                for f in 0..<frames {
                    var sum: Float = 0
                    let base = f * channels
                    for c in 0..<channels {
                        sum += interleaved[base + c]
                    }
                    dst[f] = sum * scale
                }
            } else {
                // Average non-interleaved float channels (handles 4ch MacBook mic arrays & multi-ch interfaces).
                let scale = 1.0 / Float(channels)
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        sum += floatChannels[c][f]
                    }
                    dst[f] = sum * scale
                }
            }
            return monoBuffer
        }

        // Fallback for integer PCM buffers: convert via a temporary channel-0 mono wrapper if possible.
        if let int16Channels = buffer.int16ChannelData {
            let norm: Float = 1.0 / Float(Int16.max)
            if buffer.format.isInterleaved {
                let src = int16Channels[0]
                for f in 0..<frames {
                    dst[f] = Float(src[f * channels]) * norm
                }
            } else {
                let src = int16Channels[0]
                for f in 0..<frames {
                    dst[f] = Float(src[f]) * norm
                }
            }
            return monoBuffer
        }

        return nil
    }

    private static func computeNormalizedLevel(_ samples: [Float]) -> Float {
        var sumSq: Float = 0
        for s in samples {
            sumSq += s * s
        }
        let rms = sqrt(sumSq / Float(max(1, samples.count)))
        // Map typical speech RMS (~0.005..0.18) smoothly into 0..1.
        let db = 20 * log10(max(rms, 1e-5))
        let normalized = (db + 50) / 36
        return min(1, max(0, normalized))
    }
}
