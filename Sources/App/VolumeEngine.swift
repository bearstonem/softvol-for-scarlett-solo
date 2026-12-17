import AudioToolbox
import CoreAudio
import Foundation
import os

private let log = Logger(subsystem: "com.skydive.ScarlettVolume", category: "engine")

/// Snapshot of a running session, for Diagnostics and the health check.
struct EngineStats {
    var inputCallbacks = 0
    var renderCallbacks = 0
    var underruns = 0
    var overflowFrames = 0
    var resyncs = 0
    var formatMismatches = 0
    var bufferedFrames = 0
    var primeFrames = 0
    var sampleRate: Double = 0
    var channels = 0
}

/// One running instance of the software-volume path. Needs **no microphone access**:
///
///   apps ─▶ [Scarlett output stream] ─ tap (.muted) ─▶ private aggregate (tap only, no sub-devices)
///        ─▶ tap IOProc ─▶ lock-free ring ─▶ output-only AUHAL on the Scarlett (input disabled)
///        ─▶ render: ring × gain (≤ 1.0), silence when empty
///
/// The aggregate holds only the tap, so no hardware input stream is opened. That input stream
/// is what triggered the Microphone check in the previous design. The output unit is an ordinary
/// output-only client, like any music player.
///
/// Fail-quiet: the tap (`.muted`) silences the direct full-level path for its whole lifetime.
/// If tap IO stalls or underruns, the output renders silence. On teardown our output stops
/// first and the tap is destroyed last, so the direct path never overlaps with our output.
final class TapSession: AudioSession {
    let deviceUID: String
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var outputUnit: AudioUnit?
    private var playout: PlayoutController?
    private var sampleRate: Double = 0

    func setGain(_ gain: Float) { playout?.setGain(gain) }

    func takeInputPeak() -> Float { playout?.takeInputPeak() ?? 0 }

    var stats: EngineStats {
        guard let p = playout else { return EngineStats() }
        return EngineStats(inputCallbacks: p.inputCallbacks.load(ordering: .relaxed),
                           renderCallbacks: p.renderCallbacks.load(ordering: .relaxed),
                           underruns: p.underruns.load(ordering: .relaxed),
                           overflowFrames: p.overflowFrames.load(ordering: .relaxed),
                           resyncs: p.resyncs.load(ordering: .relaxed),
                           formatMismatches: p.formatMismatches.load(ordering: .relaxed),
                           bufferedFrames: p.ring.availableFrames,
                           primeFrames: p.policy.primeFrames,
                           sampleRate: sampleRate,
                           channels: p.ring.channels)
    }

    /// Builds and starts the session at gain 0. On failure, only this session's own
    /// partially created objects are destroyed; any other running session is untouched.
    init(deviceUID uid: String) throws {
        deviceUID = uid
        do {
            try startUnchecked(deviceUID: uid)
            log.info("session started for \(uid, privacy: .public)")
        } catch {
            log.error("session start failed: \(String(describing: error), privacy: .public)")
            invalidate()
            throw error
        }
    }

    private func startUnchecked(deviceUID uid: String) throws {
        let device = try deviceID(forUID: uid)

        // 1. Our own process object: excluded from the tap so our output isn't re-captured.
        let me = CA.processObject(pid: getpid())
        guard me != kAudioObjectUnknown else {
            throw EngineError("Could not resolve this app's Core Audio process object; refusing to start (feedback risk).")
        }

        // 2. Tap on the Scarlett's output stream 0, muting the direct path while it exists.
        let desc = CATapDescription(excludingProcesses: [me], deviceUID: uid, stream: 0)
        desc.name = "Scarlett Volume tap"
        desc.isPrivate = true
        desc.muteBehavior = .muted
        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(desc, &tap), "AudioHardwareCreateProcessTap")
        tapID = tap

        // 3. Tap format (matches the device stream format) → ring and output-unit format.
        guard let tapFormat = CA.value(tap, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription()),
              tapFormat.mFormatID == kAudioFormatLinearPCM,
              tapFormat.mChannelsPerFrame > 0, tapFormat.mSampleRate > 0 else {
            throw EngineError("Could not read a usable tap format.")
        }
        let channels = Int(tapFormat.mChannelsPerFrame)
        sampleRate = tapFormat.mSampleRate
        let bufferFrames = Int(CA.value(device, kAudioDevicePropertyBufferFrameSize, initial: UInt32(512),
                                        kAudioObjectPropertyScopeOutput) ?? 512)
        let playout = PlayoutController(channels: channels, policy: .make(deviceBufferFrames: bufferFrames))
        self.playout = playout   // gain 0 until the switcher raises it

        // 4. Output-only AUHAL on the Scarlett. Renders silence until the ring is primed.
        outputUnit = try makeOutputUnit(device: device, sampleRate: tapFormat.mSampleRate,
                                        channels: channels, playout: playout)

        // 5. Private aggregate containing ONLY the tap: no hardware input, no microphone check.
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Scarlett Volume (private)",
            kAudioAggregateDeviceUIDKey: "com.skydive.ScarlettVolume.aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]],
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregate),
                  "AudioHardwareCreateAggregateDevice")
        aggregateID = aggregate

        // 6. Expect exactly one input stream (the tap) and no hardware streams.
        var inputs = CA.streams(aggregate, input: true).count
        for _ in 0..<20 where inputs != 1 {
            Thread.sleep(forTimeInterval: 0.05)   // aggregate may take a moment to publish streams
            inputs = CA.streams(aggregate, input: true).count
        }
        let outputs = CA.streams(aggregate, input: false).count
        guard inputs == 1, outputs == 0 else {
            throw EngineError("Unexpected tap-only aggregate layout: \(inputs) input / \(outputs) output streams (expected 1 / 0).")
        }

        // 7. Tap IOProc on the HAL's real-time IO thread (nil queue): copy into the ring.
        var procID: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate, nil) { _, inInput, _, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
            guard list.count > 0 else { playout.push(nil, frames: 0, channels: 0); return }
            let b = list[0]
            let ch = Int(b.mNumberChannels)
            let frames = ch > 0 ? Int(b.mDataByteSize) / (MemoryLayout<Float>.size * ch) : 0
            playout.push(b.mData?.assumingMemoryBound(to: Float.self), frames: frames, channels: ch)
        }, "AudioDeviceCreateIOProcIDWithBlock")
        ioProcID = procID
        try check(AudioDeviceStart(aggregate, procID), "AudioDeviceStart")
    }

    private func makeOutputUnit(device: AudioObjectID, sampleRate: Double, channels: Int,
                                playout: PlayoutController) throws -> AudioUnit {
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                                    componentSubType: kAudioUnitSubType_HALOutput,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple,
                                                    componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw EngineError("HAL output unit not available")
        }
        var maybeUnit: AudioUnit?
        try check(AudioComponentInstanceNew(component, &maybeUnit), "AudioComponentInstanceNew")
        guard let unit = maybeUnit else { throw EngineError("HAL output unit not created") }
        outputUnit = unit   // so invalidate() disposes it if a later step fails

        let u32 = UInt32(MemoryLayout<UInt32>.size)
        var off: UInt32 = 0, on: UInt32 = 1
        // Input (element 1) explicitly disabled: this unit never opens the Scarlett's input.
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &off, u32),
                  "EnableIO input off")
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &on, u32),
                  "EnableIO output on")
        var dev = device
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &dev, UInt32(MemoryLayout<AudioObjectID>.size)), "CurrentDevice")

        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                       &format, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "StreamFormat")

        var callback = AURenderCallbackStruct(inputProc: renderCallback,
                                              inputProcRefCon: Unmanaged.passUnretained(playout).toOpaque())
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "SetRenderCallback")
        try check(AudioUnitInitialize(unit), "AudioUnitInitialize")
        try check(AudioOutputUnitStart(unit), "AudioOutputUnitStart")
        return unit
    }

    /// Teardown order matters for fail-quiet: stop OUR output first, then the tap reader,
    /// and destroy the tap last. The direct path only becomes audible after we are silent.
    func invalidate() {
        playout?.setGain(0)
        if let unit = outputUnit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            outputUnit = nil
        }
        if let procID = ioProcID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
            ioProcID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        log.info("session invalidated")
        // `playout` is released with the session; the render callback can no longer run.
    }

    private func deviceID(forUID uid: String) throws -> AudioObjectID {
        var a = CA.address(kAudioHardwarePropertyTranslateUIDToDevice)
        var cfUID = uid as CFString
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = withUnsafeMutablePointer(to: &cfUID) {
            AudioObjectGetPropertyData(CA.system, &a, UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
        }
        guard st == noErr, id != kAudioObjectUnknown else { throw EngineError("Device \(uid) not found") }
        return id
    }

    deinit { invalidate() }
}

/// AUHAL render callback (output IO thread). Interleaved Float32 → one buffer.
private let renderCallback: AURenderCallback = { refCon, _, _, _, frameCount, ioData in
    let playout = Unmanaged<PlayoutController>.fromOpaque(refCon).takeUnretainedValue()
    guard let ioData else { return noErr }
    let list = UnsafeMutableAudioBufferListPointer(ioData)
    for i in 0..<list.count {
        guard let d = list[i].mData else { continue }
        if i == 0 {
            playout.render(into: d.assumingMemoryBound(to: Float.self), frames: Int(frameCount))
        } else {
            memset(d, 0, Int(list[i].mDataByteSize))   // unexpected extra buffers: silence
        }
    }
    return noErr
}

/// Software volume control: owns the current TapSession and replaces it with
/// make-before-break (see SessionSwitcher) on wake, format change or device change.
final class VolumeEngine {
    private lazy var switcher = SessionSwitcher<TapSession>(
        make: { try TapSession(deviceUID: $0) },
        schedule: { delay, work in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) })

    var isRunning: Bool { switcher.current != nil }
    var deviceUID: String? { switcher.current?.deviceUID }
    var stats: EngineStats { switcher.current?.stats ?? EngineStats() }
    func takeInputPeak() -> Float { switcher.current?.takeInputPeak() ?? 0 }

    func setGain(_ gain: Float) { switcher.targetGain = gain.isFinite ? min(max(gain, 0), 1) : 0 }

    /// Starts, or switches to, `deviceUID` without ever leaving the device untapped.
    /// On failure the previous session (if any) keeps running.
    func start(deviceUID uid: String) throws { try switcher.start(deviceUID: uid) }

    /// Rebuilds the current session (make-before-break). No-op when not running.
    func restart() throws { try switcher.restart() }

    /// Deliberate stop: audio returns to the hardware knob level.
    func stop() { switcher.stop() }
}
