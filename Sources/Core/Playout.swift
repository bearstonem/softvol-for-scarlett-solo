import Synchronization

/// Buffering parameters derived from the device's IO buffer size.
public struct PlayoutPolicy: Equatable {
    /// Frames buffered before playback (re)starts: the added latency.
    public let primeFrames: Int
    /// Above this, the consumer drops the oldest audio back to `primeFrames` (latency creep/drift).
    public let highWaterFrames: Int
    public let capacityFrames: Int

    public static func make(deviceBufferFrames: Int) -> PlayoutPolicy {
        let b = min(max(deviceBufferFrames, 32), 4096)
        let prime = max(256, 2 * b)
        let high = prime + 4 * b
        return PlayoutPolicy(primeFrames: prime, highWaterFrames: high,
                             capacityFrames: max(8192, 4 * high))
    }
}

/// Moves tapped audio to the output with gain, absorbing jitter between the tap's IO
/// thread and the output's IO thread. Fail-quiet: when there's no data (stalled tap,
/// format mismatch, underrun), the output is silence, never stale or unattenuated audio.
public final class PlayoutController: @unchecked Sendable {
    public let ring: AudioRingBuffer
    public let policy: PlayoutPolicy

    // Written from the main thread, read on the render thread.
    private let targetGainBits = Atomic<UInt32>(Float(0).bitPattern)

    // Counters for diagnostics (any thread may read).
    public let inputCallbacks = Atomic<Int>(0)
    public let renderCallbacks = Atomic<Int>(0)
    public let underruns = Atomic<Int>(0)
    public let overflowFrames = Atomic<Int>(0)
    public let resyncs = Atomic<Int>(0)
    public let formatMismatches = Atomic<Int>(0)
    public let inputPeakBits = Atomic<UInt32>(0)

    // Render-thread state.
    private var currentGain: Float = 0
    private var primed = false

    public init(channels: Int, policy: PlayoutPolicy) {
        self.policy = policy
        ring = AudioRingBuffer(channels: channels, capacityFrames: policy.capacityFrames)
    }

    public func setGain(_ gain: Float) {
        let g = gain.isFinite ? min(max(gain, 0), 1) : 0
        targetGainBits.store(g.bitPattern, ordering: .relaxed)
    }

    public var targetGain: Float { Float(bitPattern: targetGainBits.load(ordering: .relaxed)) }

    // MARK: Producer (tap IOProc)

    /// `src` is interleaved Float32 with `channels` channels.
    public func push(_ src: UnsafePointer<Float>?, frames: Int, channels: Int) {
        inputCallbacks.add(1, ordering: .relaxed)
        guard let src, frames > 0 else { return }
        guard channels == ring.channels else {
            formatMismatches.add(1, ordering: .relaxed)   // drop: output goes silent (fail quiet)
            return
        }
        var peak: Float = 0
        for i in 0..<(frames * channels) { let v = abs(src[i]); if v > peak { peak = v } }
        if peak.isFinite, peak > Float(bitPattern: inputPeakBits.load(ordering: .relaxed)) {
            inputPeakBits.store(peak.bitPattern, ordering: .relaxed)
        }
        let n = ring.write(src, frames: frames)
        if n < frames { overflowFrames.add(frames - n, ordering: .relaxed) }
    }

    // MARK: Consumer (output render callback)

    /// Fills `frames` interleaved frames of `ring.channels` channels into `dst`.
    public func render(into dst: UnsafeMutablePointer<Float>, frames: Int) {
        renderCallbacks.add(1, ordering: .relaxed)
        guard frames > 0 else { return }
        let ch = ring.channels
        var available = ring.availableFrames

        if !primed {
            guard available >= policy.primeFrames else {
                dst.update(repeating: 0, count: frames * ch)
                return
            }
            primed = true
            currentGain = 0                      // fade in after (re)start: no click
        }
        if available > policy.highWaterFrames {
            ring.discard(frames: available - policy.primeFrames)
            available = policy.primeFrames
            resyncs.add(1, ordering: .relaxed)
            currentGain = 0                      // discontinuity: fade in instead of clicking
        }

        let n = ring.read(into: dst, frames: min(frames, available))
        if n < frames {
            (dst + n * ch).update(repeating: 0, count: (frames - n) * ch)
            underruns.add(1, ordering: .relaxed)
            primed = false                       // wait for a full prime before resuming
        }
        currentGain = Self.applyGainRamp(dst, frames: n, channels: ch,
                                         from: currentGain, to: targetGain)
        if !primed { currentGain = 0 }
    }

    /// Multiplies interleaved samples by a linear ramp from `from` to `to` (clamped 0...1).
    /// Returns the gain reached at the end.
    @discardableResult
    public static func applyGainRamp(_ p: UnsafeMutablePointer<Float>, frames: Int, channels: Int,
                                     from: Float, to: Float) -> Float {
        let start: Float = from.isFinite ? min(max(from, 0), 1) : 0
        let target: Float = to.isFinite ? min(max(to, 0), 1) : 0
        guard frames > 0, channels > 0 else { return target }
        let step = (target - start) / Float(frames)
        for f in 0..<frames {
            let g = start + step * Float(f + 1)
            for c in 0..<channels { p[f * channels + c] *= g }
        }
        return target
    }

    public func takeInputPeak() -> Float {
        Float(bitPattern: inputPeakBits.exchange(0, ordering: .relaxed))
    }
}
