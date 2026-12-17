// Dependency-free test runner (Command Line Tools ship without XCTest).
import CoreAudio
import Foundation
import Synchronization

var failures = 0
var passes = 0
func expect(_ cond: @autoclosure () -> Bool, _ msg: String, line: Int = #line) {
    if cond() { passes += 1 } else { failures += 1; print("FAIL (line \(line)): \(msg)") }
}
func approx(_ a: Float, _ b: Float, _ tol: Float = 1e-5) -> Bool { abs(a - b) <= tol }

// MARK: VolumeCurve
expect(VolumeCurve.gain(forLevel: 0) == 0, "level 0 is silent")
expect(VolumeCurve.gain(forLevel: 1) == 1, "level 1 is unity")
expect(VolumeCurve.gain(forLevel: 5) == 1, "never amplifies above unity")
expect(VolumeCurve.gain(forLevel: -1) == 0, "negative clamps to silence")
expect(VolumeCurve.gain(forLevel: .nan) == 0, "NaN is silent")
expect(approx(VolumeCurve.gain(forLevel: 0.5), Float(pow(10.0, -25.0 / 20.0))), "0.5 is -25 dB")
do {
    var prev: Float = -1, mono = true
    for i in 0...100 { let g = VolumeCurve.gain(forLevel: Double(i) / 100); if g <= prev { mono = false }; prev = g }
    expect(mono, "curve strictly increasing")
}
expect(VolumeCurve.step(0.5, up: true, fine: false) == 9.0 / 16, "step up")
expect(VolumeCurve.step(0.5, up: false, fine: false) == 7.0 / 16, "step down")
expect(VolumeCurve.step(1, up: true, fine: false) == 1, "clamp at top")
expect(VolumeCurve.step(0, up: false, fine: false) == 0, "clamp at bottom")
expect(VolumeCurve.step(0.5, up: true, fine: true) == 33.0 / 64, "fine step")
expect(VolumeCurve.step(0.51, up: true, fine: false) == 9.0 / 16, "off-grid level snaps then steps")
expect(VolumeCurve.describe(level: 0.5, muted: false) == "50% (-25.0 dB)", "describe: \(VolumeCurve.describe(level: 0.5, muted: false))")
expect(VolumeCurve.describe(level: 0.5, muted: true) == "Muted", "describe muted")

// MARK: MediaKeyDecoder
let up = MediaKeyDecoder.decode(subtype: 8, data1: MediaKeyDecoder.encode(keyCode: 0, down: true))
expect(up == MediaKeyEvent(action: .volumeUp, isDown: true, isRepeat: false), "vol up down")
expect(MediaKeyDecoder.decode(subtype: 8, data1: MediaKeyDecoder.encode(keyCode: 1, down: false))
       == MediaKeyEvent(action: .volumeDown, isDown: false, isRepeat: false), "vol down up")
expect(MediaKeyDecoder.decode(subtype: 8, data1: MediaKeyDecoder.encode(keyCode: 7, down: true, isRepeat: true))
       == MediaKeyEvent(action: .mute, isDown: true, isRepeat: true), "mute repeat")
expect(MediaKeyDecoder.decode(subtype: 8, data1: MediaKeyDecoder.encode(keyCode: 16, down: true)) == nil, "play/pause ignored")
expect(MediaKeyDecoder.decode(subtype: 8, data1: MediaKeyDecoder.encode(keyCode: 2, down: true)) == nil, "brightness ignored")
expect(MediaKeyDecoder.decode(subtype: 7, data1: MediaKeyDecoder.encode(keyCode: 0, down: true)) == nil, "wrong subtype ignored")
expect(MediaKeyDecoder.decode(subtype: 8, data1: 0x0000_0C00) == nil, "unknown key state ignored")

// MARK: ScarlettModel
expect(ScarlettModel.describe(vendorID: 0x1235, productID: 0x8211) == "Scarlett Solo 3rd Gen", "solo gen3")
expect(ScarlettModel.describe(vendorID: 0x1235, productID: 0x8218) == "Scarlett Solo 4th Gen", "solo gen4")
expect(ScarlettModel.isSoloGen3(vendorID: 4661, productID: 33297), "decimal IDs from ioreg = 0x1235:0x8211")
expect(!ScarlettModel.isSoloGen3(vendorID: 0x1235, productID: 0x8218), "gen4 is not gen3")
expect(ScarlettModel.serial(fromCoreAudioUID: "AppleUSBAudioEngine:Focusrite:Scarlett Solo USB:ABC123:1,2") == "ABC123", "serial parse")
expect(ScarlettModel.serial(fromCoreAudioUID: "BuiltInSpeakerDevice") == nil, "non-USB uid")
expect(ScarlettModel.isFocusriteSoloUID("AppleUSBAudioEngine:Focusrite:Scarlett Solo USB:X:1,2", name: "Scarlett Solo USB"), "solo uid match")
expect(!ScarlettModel.isFocusriteSoloUID("com.skydive.scarlettvolume.aggregate.X", name: "Scarlett Volume (private)"),
       "our own private aggregate device must never match")

// MARK: AudioRingBuffer
func buf(_ values: [Float]) -> UnsafeMutablePointer<Float> {
    let p = UnsafeMutablePointer<Float>.allocate(capacity: max(values.count, 1))
    p.initialize(from: values, count: values.count)
    return p
}
func arr(_ p: UnsafeMutablePointer<Float>, _ n: Int) -> [Float] { Array(UnsafeBufferPointer(start: p, count: n)) }

do { // basic stereo write/read
    let r = AudioRingBuffer(channels: 2, capacityFrames: 8)
    expect(r.write(buf([1, 2, 3, 4, 5, 6]), frames: 3) == 3, "write 3 frames")
    expect(r.availableFrames == 3, "available 3")
    let out = buf(Array(repeating: 0, count: 6))
    expect(r.read(into: out, frames: 3) == 3 && arr(out, 6) == [1, 2, 3, 4, 5, 6], "read back interleaved")
    expect(r.availableFrames == 0, "empty after read")
}
do { // wrap-around keeps order
    let r = AudioRingBuffer(channels: 1, capacityFrames: 5)
    r.write(buf([0, 1, 2, 3]), frames: 4)
    let out = buf(Array(repeating: 0, count: 5))
    r.read(into: out, frames: 3)                         // read 0,1,2
    expect(r.write(buf([4, 5, 6, 7]), frames: 4) == 4, "wrapping write fits")
    expect(r.read(into: out, frames: 5) == 5 && arr(out, 5) == [3, 4, 5, 6, 7], "wrapped read in order")
}
do { // overflow drops new frames, never overwrites unread data
    let r = AudioRingBuffer(channels: 1, capacityFrames: 4)
    expect(r.write(buf([1, 2, 3]), frames: 3) == 3, "fill 3")
    expect(r.write(buf([4, 5, 6]), frames: 3) == 1, "only 1 fits")
    let out = buf(Array(repeating: 0, count: 4))
    expect(r.read(into: out, frames: 8) == 4 && arr(out, 4) == [1, 2, 3, 4], "oldest data intact")
    expect(r.write(buf([9]), frames: 0) == 0, "zero-frame write")
}
do { // short read and discard
    let r = AudioRingBuffer(channels: 1, capacityFrames: 8)
    r.write(buf([1, 2, 3, 4, 5]), frames: 5)
    expect(r.discard(frames: 3) == 3 && r.availableFrames == 2, "discard oldest")
    let out = buf([9, 9, 9, 9])
    expect(r.read(into: out, frames: 4) == 2 && arr(out, 2) == [4, 5], "short read returns what exists")
    expect(r.discard(frames: 10) == 0, "discard on empty")
}
do { // concurrent SPSC stress: one producer thread, one consumer thread, odd chunk sizes
    let r = AudioRingBuffer(channels: 2, capacityFrames: 257)
    let total = 400_000
    let done = Atomic<Bool>(false)
    let producer = Thread {
        let chunk = UnsafeMutablePointer<Float>.allocate(capacity: 2 * 97)
        var next = 0
        var size = 1
        while next < total {
            let n = min(size, total - next)
            for f in 0..<n { chunk[2 * f] = Float(next + f); chunk[2 * f + 1] = -Float(next + f) }
            var off = 0
            while off < n { off += r.write(chunk + 2 * off, frames: n - off) }   // retry until it fits
            next += n
            size = size % 97 + 1
        }
        chunk.deallocate()
        done.store(true, ordering: .releasing)
    }
    producer.start()
    let out = UnsafeMutablePointer<Float>.allocate(capacity: 2 * 61)
    var expected = 0
    var ok = true
    var size = 1
    while expected < total {
        let n = r.read(into: out, frames: size)
        for f in 0..<n where out[2 * f] != Float(expected + f) || out[2 * f + 1] != -Float(expected + f) { ok = false }
        expected += n
        size = size % 61 + 1
        if !ok { break }
    }
    out.deallocate()
    while !done.load(ordering: .acquiring) { usleep(100) }
    expect(ok && expected == total, "SPSC stress: \(total) frames in order, no loss/dup/tearing")
}

// MARK: PlayoutPolicy
do {
    let p = PlayoutPolicy.make(deviceBufferFrames: 512)
    expect(p.primeFrames == 1024 && p.highWaterFrames == 3072, "policy for 512-frame buffers: \(p)")
    expect(p.capacityFrames >= 4 * p.highWaterFrames, "capacity well above high water")
    let tiny = PlayoutPolicy.make(deviceBufferFrames: 0)
    expect(tiny.primeFrames >= 256 && tiny.highWaterFrames > tiny.primeFrames, "sane minimum")
    let huge = PlayoutPolicy.make(deviceBufferFrames: 1_000_000)
    expect(huge.primeFrames <= 8192, "clamped maximum")
}

// MARK: PlayoutController
func controller(prime: Int = 4, high: Int = 12, cap: Int = 32, ch: Int = 1) -> PlayoutController {
    PlayoutController(channels: ch, policy: PlayoutPolicy(primeFrames: prime, highWaterFrames: high, capacityFrames: cap))
}
func render(_ c: PlayoutController, _ frames: Int) -> [Float] {
    let out = UnsafeMutablePointer<Float>.allocate(capacity: frames * c.ring.channels)
    out.initialize(repeating: 99, count: frames * c.ring.channels)   // garbage must be overwritten
    c.render(into: out, frames: frames)
    defer { out.deallocate() }
    return arr(out, frames * c.ring.channels)
}
func push(_ c: PlayoutController, _ values: [Float], ch: Int = 1) {
    let p = buf(values); c.push(p, frames: values.count / ch, channels: ch); p.deallocate()
}

do { // no input at all -> silence (fail quiet), never garbage
    let c = controller(); c.setGain(1)
    expect(render(c, 8).allSatisfy { $0 == 0 }, "no data renders silence")
    expect(c.underruns.load(ordering: .relaxed) == 0, "not counted as underrun before first prime")
}
do { // below prime level -> silence; at prime -> plays, fading in from 0
    let c = controller(prime: 4); c.setGain(1)
    push(c, [1, 1, 1])
    expect(render(c, 2).allSatisfy { $0 == 0 }, "below prime: silent")
    push(c, [1, 1, 1, 1, 1])                               // now 8 frames
    let o = render(c, 4)
    expect(o.first! > 0 && o.first! < 0.5 && approx(o.last!, 1), "fade-in ramp on start: \(o)")
    expect(zip(o, o.dropFirst()).allSatisfy { $0 <= $1 }, "fade-in monotonic")
    expect(render(c, 4).allSatisfy { approx($0, 1) }, "then steady at unity")
}
do { // gain applied, never above unity
    let c = controller(prime: 2); c.setGain(0.5)
    push(c, Array(repeating: 0.8, count: 12))
    _ = render(c, 2)                                        // ramp-in buffer
    expect(render(c, 4).allSatisfy { approx($0, 0.4) }, "gain 0.5 applied")
    c.setGain(7)
    _ = render(c, 2)
    expect(render(c, 2).allSatisfy { approx($0, 0.8) }, "gain clamped to 1 (never amplifies)")
    c.setGain(.nan)
    expect(c.targetGain == 0, "NaN gain -> 0")
}
do { // underrun: tail silenced, counted, then waits for full prime before resuming
    let c = controller(prime: 4); c.setGain(1)
    push(c, Array(repeating: 1, count: 6))
    _ = render(c, 4)                                        // consumes 4, 2 left
    let o = render(c, 4)
    expect(o[0] == 1 && o[1] == 1 && o[2] == 0 && o[3] == 0, "partial then silent tail: \(o)")
    expect(c.underruns.load(ordering: .relaxed) == 1, "underrun counted")
    push(c, [1, 1])
    expect(render(c, 2).allSatisfy { $0 == 0 }, "re-priming: silent until prime level reached")
    push(c, [1, 1])
    let resumed = render(c, 4)
    expect(resumed.first! < 0.5 && approx(resumed.last!, 1), "resumes with fade-in, no click")
}
do { // overflow: producer drops, counted; consumer resyncs when latency exceeds high water
    let c = controller(prime: 4, high: 12, cap: 16); c.setGain(1)
    push(c, (0..<20).map(Float.init))                      // 16 fit, 4 dropped
    expect(c.overflowFrames.load(ordering: .relaxed) == 4, "overflow frames counted")
    let o = render(c, 2)                                    // 16 > 12 -> discard to 4 (keeps 12...15)
    expect(c.resyncs.load(ordering: .relaxed) == 1, "resync counted")
    expect(o[0] < 12 * 0.6 && approx(o[1], 13), "resync keeps the newest audio, fades in: \(o)")
    expect(c.ring.availableFrames == 2, "latency back near prime level")
}
do { // format mismatch from the tap -> dropped, output silent
    let c = controller(prime: 2, ch: 2); c.setGain(1)
    push(c, [1, 1, 1, 1, 1, 1], ch: 1)                     // mono into a stereo ring
    expect(c.formatMismatches.load(ordering: .relaxed) == 1, "mismatch counted")
    expect(render(c, 3).allSatisfy { $0 == 0 }, "mismatch renders silence")
    c.push(nil, frames: 4, channels: 2)
    expect(c.inputCallbacks.load(ordering: .relaxed) == 2, "nil input counted as a callback, ignored")
}
do { // stereo interleaving and peak meter
    let c = controller(prime: 2, ch: 2); c.setGain(1)
    push(c, [0.1, -0.7, 0.2, 0.3, 0.1, 0.1, 0.1, 0.1], ch: 2)
    expect(c.takeInputPeak() == 0.7 && c.takeInputPeak() == 0, "peak is |max| and resets")
    _ = render(c, 2)
    let o = render(c, 2)
    expect(approx(o[0], 0.1) && approx(o[1], 0.1), "stereo order preserved")
}
do { // ramp helper
    let p = buf([1, 1, 1, 1])
    let end = PlayoutController.applyGainRamp(p, frames: 2, channels: 2, from: 0, to: 1)
    expect(end == 1 && approx(p[0], 0.5) && approx(p[1], 0.5) && approx(p[2], 1) && approx(p[3], 1), "ramp per frame")
    let q = buf([1, 1])
    PlayoutController.applyGainRamp(q, frames: 2, channels: 1, from: .nan, to: .infinity)
    expect(q[0] >= 0 && q[0] <= 1 && q[1] <= 1, "non-finite gains are safe")
}

// MARK: SessionSwitcher (make-before-break)
final class FakeSession: AudioSession {
    let deviceUID: String
    let id: Int
    var gain: Float = -1
    var alive = true
    let logger: (String) -> Void
    init(_ uid: String, _ id: Int, _ logger: @escaping (String) -> Void) {
        deviceUID = uid; self.id = id; self.logger = logger; logger("create \(id)")
    }
    func setGain(_ g: Float) { gain = g; logger("gain \(id) \(g)") }
    func invalidate() { alive = false; logger("invalidate \(id)") }
}
final class Harness {
    var events: [String] = []
    var pending: [() -> Void] = []
    var nextID = 0
    var failNext = false
    var sessions: [FakeSession] = []
    lazy var switcher = SessionSwitcher<FakeSession>(
        make: { [unowned self] uid in
            if self.failNext { self.failNext = false; self.events.append("make failed"); throw EngineFailure() }
            self.nextID += 1
            let s = FakeSession(uid, self.nextID) { [unowned self] in self.events.append($0) }
            self.sessions.append(s)
            return s
        },
        schedule: { [unowned self] _, work in self.pending.append(work) })
    func runScheduled() { let p = pending; pending = []; p.forEach { $0() } }
    /// Number of sessions alive at every point: must never drop to 0 during a restart.
    var alive: Int { sessions.filter(\.alive).count }
}
struct EngineFailure: Error {}

do { // first start goes straight to the target gain
    let h = Harness()
    h.switcher.targetGain = 0.5
    try! h.switcher.start(deviceUID: "S")
    expect(h.sessions[0].gain == 0.5, "first session at target")
    expect(h.pending.isEmpty, "no handover needed for first start")
}
do { // restart: new session exists before the old is invalidated; never zero sessions alive
    let h = Harness()
    h.switcher.targetGain = 0.5
    try! h.switcher.start(deviceUID: "S")
    try! h.switcher.restart()
    expect(h.alive == 2, "both alive during handover (direct path stays muted)")
    expect(h.sessions[0].gain == 0 && h.sessions[1].gain == 0, "both silent during handover: no doubling, no burst")
    let createIdx = h.events.firstIndex(of: "create 2")!
    expect(!h.events[..<createIdx].contains("invalidate 1"), "old not invalidated before new is created")
    h.switcher.targetGain = 0.9   // user moves slider mid-handover
    expect(h.sessions[1].gain == 0, "gain held back until handover completes")
    h.runScheduled()
    expect(!h.sessions[0].alive && h.sessions[1].alive && h.alive == 1, "old retired after handover")
    expect(h.sessions[1].gain == 0.9, "new session at latest target after handover")
    let inv = h.events.firstIndex(of: "invalidate 1")!
    let up = h.events.lastIndex(of: "gain 2 0.9")!
    expect(inv < up, "volume restored only after the old session is gone")
}
do { // failed restart keeps the old session (fail quiet, never fail loud)
    let h = Harness()
    h.switcher.targetGain = 0.3
    try! h.switcher.start(deviceUID: "S")
    h.failNext = true
    var threw = false
    do { try h.switcher.restart() } catch { threw = true }
    expect(threw, "restart reports the failure")
    expect(h.sessions[0].alive && h.switcher.current === h.sessions[0], "old session kept after failed restart")
    expect(h.sessions[0].gain == 0.3, "old session keeps its gain")
    expect(!h.events.contains("invalidate 1"), "nothing torn down on failure")
}
do { // rapid double restart
    let h = Harness()
    h.switcher.targetGain = 0.4
    try! h.switcher.start(deviceUID: "S")
    try! h.switcher.restart()
    try! h.switcher.restart()
    expect(h.alive == 3 && h.switcher.current === h.sessions[2], "newest is current")
    h.runScheduled()
    expect(h.alive == 1 && h.sessions[2].alive && h.sessions[2].gain == 0.4, "all old retired, newest at target")
}
do { // stop tears everything down, including sessions mid-handover; late callbacks are harmless
    let h = Harness()
    try! h.switcher.start(deviceUID: "S")
    try! h.switcher.restart()
    h.switcher.stop()
    expect(h.alive == 0 && h.switcher.current == nil, "stop invalidates all")
    h.runScheduled()
    expect(h.alive == 0, "late handover callback after stop does nothing")
}
do { // restart when not running is a no-op
    let h = Harness()
    try! h.switcher.restart()
    expect(h.sessions.isEmpty, "restart without session does nothing")
}
do { // switching device (e.g. replug gives a new UID) also uses make-before-break
    let h = Harness()
    h.switcher.targetGain = 0.5
    try! h.switcher.start(deviceUID: "A")
    try! h.switcher.start(deviceUID: "B")
    expect(h.alive == 2 && h.switcher.current?.deviceUID == "B", "new device session made before old dropped")
    h.runScheduled()
    expect(h.alive == 1 && h.sessions[1].gain == 0.5, "device switch completes at target")
}

print("\(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
