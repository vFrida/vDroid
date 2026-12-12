import AVFoundation
import CDBusDisplay
import Foundation
import os

/// Receives guest PCM audio streams over QEMU's `org.qemu.Display1.AudioOutListener`
/// and plays them through `AVAudioEngine` with in-app volume and mute control.
final class AudioBridge: ObservableObject {
    @Published var isMuted: Bool = false {
        didSet { syncGain() }
    }
    @Published var volume: Float = 1.0 {
        didSet {
            let clamped = min(max(volume, 0), 1)
            if clamped != volume { volume = clamped }
            UserDefaults.standard.set(clamped, forKey: Self.volumeDefaultsKey)
            syncGain()
        }
    }
    @Published private(set) var connected = false
    @Published private(set) var streamActive = false

    private struct StreamFormat {
        let bits: UInt8
        let isSigned: Bool
        let isFloat: Bool
        let sampleRate: UInt32
        let channels: Int
        let bytesPerFrame: Int
        let bigEndian: Bool
    }

    /// Fixed-capacity Float32 ring buffer protected by `os_unfair_lock` so the
    /// CoreAudio real-time render callback never allocates or blocks on Swift locks.
    private final class PCMRingBuffer {
        private var lock = os_unfair_lock()
        private var storage: [Float]
        private var readIndex = 0
        private var writeIndex = 0
        private var count = 0
        var gain: Float = 1.0
        var enabled: Bool = false

        init(capacity: Int) {
            storage = [Float](repeating: 0, count: max(1024, capacity))
        }

        func clear() {
            os_unfair_lock_lock(&lock)
            readIndex = 0
            writeIndex = 0
            count = 0
            os_unfair_lock_unlock(&lock)
        }

        func setGain(_ value: Float) {
            os_unfair_lock_lock(&lock)
            gain = value
            os_unfair_lock_unlock(&lock)
        }

        func setEnabled(_ value: Bool) {
            os_unfair_lock_lock(&lock)
            enabled = value
            if !value {
                readIndex = 0
                writeIndex = 0
                count = 0
            }
            os_unfair_lock_unlock(&lock)
        }

        func write(_ samples: [Float]) {
            guard !samples.isEmpty else { return }
            os_unfair_lock_lock(&lock)
            let cap = storage.count
            // If incoming burst exceeds capacity, keep only the tail so latency stays bounded.
            let startOffset = samples.count > cap ? (samples.count - cap) : 0
            let incoming = samples.count - startOffset
            let overflow = (count + incoming) - cap
            if overflow > 0 {
                readIndex = (readIndex + overflow) % cap
                count -= overflow
            }
            for i in startOffset..<samples.count {
                storage[writeIndex] = samples[i]
                writeIndex += 1
                if writeIndex == cap { writeIndex = 0 }
            }
            count += incoming
            os_unfair_lock_unlock(&lock)
        }

        /// Reads interleaved Float32 samples into a non-interleaved `AudioBufferList`.
        func readDeinterleaved(into bufferList: UnsafeMutableAudioBufferListPointer,
                               frameCount: Int,
                               channels: Int) {
            os_unfair_lock_lock(&lock)
            let currentGain = enabled ? gain : 0
            let availableFrames = count / max(1, channels)
            let framesToRead = min(frameCount, availableFrames)
            let cap = storage.count

            for ch in 0..<min(channels, bufferList.count) {
                guard let dst = bufferList[ch].mData?.assumingMemoryBound(to: Float.self) else { continue }
                for frame in 0..<frameCount {
                    dst[frame] = 0
                }
            }

            if framesToRead > 0 {
                for frame in 0..<framesToRead {
                    for ch in 0..<channels {
                        let sample = storage[readIndex] * currentGain
                        readIndex += 1
                        if readIndex == cap { readIndex = 0 }
                        if ch < bufferList.count,
                           let dst = bufferList[ch].mData?.assumingMemoryBound(to: Float.self) {
                            dst[frame] = sample
                        }
                    }
                }
                count -= framesToRead * channels
            }
            os_unfair_lock_unlock(&lock)
        }
    }

    private let stateLock = NSLock()
    private var handle: OpaquePointer?
    private var activeStreamID: UInt64?
    private var format: StreamFormat?
    private var ringBuffer: PCMRingBuffer?
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var guestMuted = false
    private var guestVolume: Float = 1.0

    private static let volumeDefaultsKey = "vDroid.audioVolume"
    private static let legacyVolumeDefaultsKey = "VirtDroid.audioVolume"

    init() {
        if UserDefaults.standard.object(forKey: Self.volumeDefaultsKey) != nil {
            let saved = UserDefaults.standard.float(forKey: Self.volumeDefaultsKey)
            volume = min(max(saved, 0), 1)
        } else if UserDefaults.standard.object(forKey: Self.legacyVolumeDefaultsKey) != nil {
            let saved = UserDefaults.standard.float(forKey: Self.legacyVolumeDefaultsKey)
            volume = min(max(saved, 0), 1)
        }
    }

    func toggleMute() {
        isMuted.toggle()
    }

    func start(busAddress: String) throws {
        stop()

        var errorMessage: UnsafeMutablePointer<CChar>?
        let context = Unmanaged.passUnretained(self).toOpaque()
        var callbacks = VDAudioCallbacks(
            on_init: { userData, streamID, bits, isSigned, isFloat, freq, nchannels, bytesPerFrame, bigEndian in
                guard let userData else { return }
                let bridge = Unmanaged<AudioBridge>.fromOpaque(userData).takeUnretainedValue()
                bridge.handleInit(
                    streamID: streamID,
                    format: StreamFormat(
                        bits: bits,
                        isSigned: isSigned != 0,
                        isFloat: isFloat != 0,
                        sampleRate: freq,
                        channels: max(1, Int(nchannels)),
                        bytesPerFrame: max(1, Int(bytesPerFrame)),
                        bigEndian: bigEndian != 0
                    )
                )
            },
            on_fini: { userData, streamID in
                guard let userData else { return }
                let bridge = Unmanaged<AudioBridge>.fromOpaque(userData).takeUnretainedValue()
                bridge.handleFini(streamID: streamID)
            },
            on_enabled: { userData, streamID, enabled in
                guard let userData else { return }
                let bridge = Unmanaged<AudioBridge>.fromOpaque(userData).takeUnretainedValue()
                bridge.handleEnabled(streamID: streamID, enabled: enabled != 0)
            },
            on_volume: { userData, streamID, mute, volumeBytes, length in
                guard let userData else { return }
                let bridge = Unmanaged<AudioBridge>.fromOpaque(userData).takeUnretainedValue()
                var avg: Float = 1.0
                if let volumeBytes, length > 0 {
                    var sum: Float = 0
                    for i in 0..<Int(length) {
                        sum += Float(volumeBytes[i]) / 255.0
                    }
                    avg = sum / Float(length)
                }
                bridge.handleGuestVolume(streamID: streamID, mute: mute != 0, volume: avg)
            },
            on_write: { userData, streamID, data, length in
                guard let userData, let data, length > 0 else { return }
                let bridge = Unmanaged<AudioBridge>.fromOpaque(userData).takeUnretainedValue()
                bridge.handleWrite(streamID: streamID, data: data, length: Int(length))
            }
        )

        let audioHandle = busAddress.withCString { bus in
            vd_dbus_audio_start(bus, &callbacks, context, &errorMessage)
        }

        guard let audioHandle else {
            let message = errorMessage.map { String(cString: $0) } ?? "failed to start D-Bus audio"
            if let errorMessage {
                vd_dbus_display_free_error(errorMessage)
            }
            throw NSError(domain: "vDroid.Audio", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }

        stateLock.lock()
        handle = audioHandle
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.connected = true
        }
    }

    func stop() {
        stateLock.lock()
        let currentHandle = handle
        handle = nil
        stateLock.unlock()

        if let currentHandle {
            vd_dbus_audio_stop(currentHandle)
        }

        stateLock.lock()
        teardownEngineLocked()
        activeStreamID = nil
        format = nil
        guestMuted = false
        guestVolume = 1.0
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.connected = false
            self?.streamActive = false
        }
    }

    // MARK: D-Bus Audio callbacks (vdroid-audio thread)

    private func handleInit(streamID: UInt64, format: StreamFormat) {
        stateLock.lock()
        defer { stateLock.unlock() }

        teardownEngineLocked()
        activeStreamID = streamID
        self.format = format

        let channels = format.channels
        let sampleRate = Double(max(8000, format.sampleRate))
        // ~250 ms ring buffer bounds worst-case latency.
        let ring = PCMRingBuffer(capacity: Int(sampleRate) * channels / 4)
        ring.setGain(effectiveGainLocked())
        ring.setEnabled(false)
        ringBuffer = ring

        guard let avFormat = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: AVAudioChannelCount(channels)
        ) else {
            return
        }

        let newEngine = AVAudioEngine()
        let node = AVAudioSourceNode(format: avFormat) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            ring.readDeinterleaved(into: abl, frameCount: Int(frameCount), channels: channels)
            return noErr
        }

        newEngine.attach(node)
        newEngine.connect(node, to: newEngine.mainMixerNode, format: avFormat)
        newEngine.prepare()

        engine = newEngine
        sourceNode = node
    }

    private func handleFini(streamID: UInt64) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeStreamID == streamID else { return }
        teardownEngineLocked()
        activeStreamID = nil
        format = nil
        DispatchQueue.main.async { [weak self] in
            self?.streamActive = false
        }
    }

    private func handleEnabled(streamID: UInt64, enabled: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeStreamID == streamID else { return }
        ringBuffer?.setEnabled(enabled)
        if enabled {
            if let engine, !engine.isRunning {
                try? engine.start()
            }
        } else {
            engine?.pause()
        }
        DispatchQueue.main.async { [weak self] in
            self?.streamActive = enabled
        }
    }

    private func handleGuestVolume(streamID: UInt64, mute: Bool, volume: Float) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeStreamID == streamID || activeStreamID == nil else { return }
        guestMuted = mute
        guestVolume = min(max(volume, 0), 1)
        ringBuffer?.setGain(effectiveGainLocked())
    }

    private func handleWrite(streamID: UInt64, data: UnsafePointer<UInt8>, length: Int) {
        stateLock.lock()
        guard activeStreamID == streamID,
              let format,
              let ring = ringBuffer else {
            stateLock.unlock()
            return
        }
        if let engine, !engine.isRunning {
            ring.setEnabled(true)
            try? engine.start()
        }
        stateLock.unlock()

        let samples = Self.decodePCM(data: data, length: length, format: format)
        ring.write(samples)
    }

    private func teardownEngineLocked() {
        ringBuffer?.setEnabled(false)
        ringBuffer?.clear()
        if let engine {
            engine.stop()
            if let sourceNode {
                engine.detach(sourceNode)
            }
        }
        sourceNode = nil
        engine = nil
        ringBuffer = nil
    }

    private func syncGain() {
        stateLock.lock()
        let gain = effectiveGainLocked()
        ringBuffer?.setGain(gain)
        stateLock.unlock()
    }

    private func effectiveGainLocked() -> Float {
        if isMuted || guestMuted { return 0 }
        return volume * guestVolume
    }

    // MARK: PCM decoding

    private static func decodePCM(data: UnsafePointer<UInt8>, length: Int, format: StreamFormat) -> [Float] {
        let bytesPerSample = max(1, Int(format.bits) / 8)
        let sampleCount = length / bytesPerSample
        guard sampleCount > 0 else { return [] }

        var output = [Float]()
        output.reserveCapacity(sampleCount)

        switch (format.bits, format.isFloat, format.isSigned) {
        case (16, false, true):
            for i in 0..<sampleCount {
                let b0 = UInt16(data[i * 2])
                let b1 = UInt16(data[i * 2 + 1])
                let raw = format.bigEndian ? ((b0 << 8) | b1) : ((b1 << 8) | b0)
                let signed = Int16(bitPattern: raw)
                output.append(Float(signed) / 32768.0)
            }
        case (32, true, _):
            for i in 0..<sampleCount {
                let off = i * 4
                let bits: UInt32
                if format.bigEndian {
                    bits = (UInt32(data[off]) << 24) | (UInt32(data[off + 1]) << 16)
                        | (UInt32(data[off + 2]) << 8) | UInt32(data[off + 3])
                } else {
                    bits = UInt32(data[off]) | (UInt32(data[off + 1]) << 8)
                        | (UInt32(data[off + 2]) << 16) | (UInt32(data[off + 3]) << 24)
                }
                output.append(Float(bitPattern: bits))
            }
        case (32, false, true):
            for i in 0..<sampleCount {
                let off = i * 4
                let raw: UInt32
                if format.bigEndian {
                    raw = (UInt32(data[off]) << 24) | (UInt32(data[off + 1]) << 16)
                        | (UInt32(data[off + 2]) << 8) | UInt32(data[off + 3])
                } else {
                    raw = UInt32(data[off]) | (UInt32(data[off + 1]) << 8)
                        | (UInt32(data[off + 2]) << 16) | (UInt32(data[off + 3]) << 24)
                }
                output.append(Float(Int32(bitPattern: raw)) / 2147483648.0)
            }
        case (8, false, false):
            for i in 0..<sampleCount {
                output.append((Float(data[i]) - 128.0) / 128.0)
            }
        case (8, false, true):
            for i in 0..<sampleCount {
                output.append(Float(Int8(bitPattern: data[i])) / 128.0)
            }
        default:
            break
        }
        return output
    }
}
