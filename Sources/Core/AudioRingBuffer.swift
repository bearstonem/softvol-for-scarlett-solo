import Synchronization

/// Lock-free single-producer / single-consumer ring of interleaved Float32 frames.
///
/// Producer: the tap's IOProc (aggregate device IO thread).
/// Consumer: the output unit's render callback (Scarlett output IO thread).
/// No allocation, locks or syscalls after init. The producer never overwrites unread data:
/// if the ring is full, incoming frames are dropped and reported. Only the consumer
/// moves the read index (read/discard).
public final class AudioRingBuffer: @unchecked Sendable {
    public let channels: Int
    public let capacityFrames: Int
    private let data: UnsafeMutablePointer<Float>
    // Monotonic frame counters; Int (64-bit) never wraps in practice.
    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)

    public init(channels: Int, capacityFrames: Int) {
        precondition(channels > 0 && capacityFrames > 0)
        self.channels = channels
        self.capacityFrames = capacityFrames
        data = .allocate(capacity: channels * capacityFrames)
        data.initialize(repeating: 0, count: channels * capacityFrames)
    }

    deinit { data.deallocate() }

    /// Frames written but not yet read (safe from either side).
    public var availableFrames: Int {
        let r = readIndex.load(ordering: .acquiring)
        let w = writeIndex.load(ordering: .acquiring)
        return max(0, min(capacityFrames, w - r))
    }

    /// Producer only. Copies up to `frames` frames; returns how many fit.
    @discardableResult
    public func write(_ src: UnsafePointer<Float>, frames: Int) -> Int {
        guard frames > 0 else { return 0 }
        let w = writeIndex.load(ordering: .relaxed)
        let r = readIndex.load(ordering: .acquiring)      // consumer finished with these slots
        let free = capacityFrames - (w - r)
        let n = min(frames, max(0, free))
        guard n > 0 else { return 0 }
        copy(frames: n, ringStart: w % capacityFrames) { ringPtr, srcOffset, count in
            ringPtr.update(from: src + srcOffset * channels, count: count * channels)
        }
        writeIndex.store(w + n, ordering: .releasing)      // publish the data
        return n
    }

    /// Consumer only. Copies up to `frames` frames into `dst`; returns how many were available.
    @discardableResult
    public func read(into dst: UnsafeMutablePointer<Float>, frames: Int) -> Int {
        guard frames > 0 else { return 0 }
        let r = readIndex.load(ordering: .relaxed)
        let w = writeIndex.load(ordering: .acquiring)      // see the producer's data
        let n = min(frames, max(0, w - r))
        guard n > 0 else { return 0 }
        copy(frames: n, ringStart: r % capacityFrames) { ringPtr, dstOffset, count in
            (dst + dstOffset * channels).update(from: ringPtr, count: count * channels)
        }
        readIndex.store(r + n, ordering: .releasing)       // hand the slots back
        return n
    }

    /// Consumer only. Drops up to `frames` of the oldest unread frames.
    @discardableResult
    public func discard(frames: Int) -> Int {
        guard frames > 0 else { return 0 }
        let r = readIndex.load(ordering: .relaxed)
        let w = writeIndex.load(ordering: .acquiring)
        let n = min(frames, max(0, w - r))
        readIndex.store(r + n, ordering: .releasing)
        return n
    }

    /// Calls `body` once or twice (when the span wraps) with (ring pointer, offset in caller's buffer, frame count).
    @inline(__always)
    private func copy(frames n: Int, ringStart: Int, _ body: (UnsafeMutablePointer<Float>, Int, Int) -> Void) {
        let first = min(n, capacityFrames - ringStart)
        body(data + ringStart * channels, 0, first)
        if first < n { body(data, first, n - first) }
    }
}
