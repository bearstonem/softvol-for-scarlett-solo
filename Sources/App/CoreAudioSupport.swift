import AudioToolbox
import CoreAudio
import Foundation
import IOKit

struct CoreAudioError: Error, CustomStringConvertible {
    let status: OSStatus
    let operation: String
    var description: String {
        let u = UInt32(bitPattern: status)
        let bytes = [24, 16, 8, 0].map { UInt8((u >> UInt32($0)) & 0xFF) }
        let code = bytes.allSatisfy { $0 >= 32 && $0 < 127 } ? " '\(String(decoding: bytes, as: UTF8.self))'" : ""
        return "\(operation) failed (OSStatus \(status)\(code))"
    }
}

struct EngineError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

@discardableResult
func check(_ status: OSStatus, _ operation: String) throws -> OSStatus {
    if status != noErr { throw CoreAudioError(status: status, operation: operation) }
    return status
}

/// Small read-only helpers over the Core Audio HAL object model.
enum CA {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ sel: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: element)
    }

    static func string(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector,
                       _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> String? {
        var a = address(sel, scope)
        var value: Unmanaged<CFString>? = nil
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    static func value<T: BitwiseCopyable>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, initial: T,
                         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
        var a = address(sel, scope)
        var v = initial
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
    }

    static func objects(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var a = address(sel, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    static func devices() -> [AudioObjectID] { objects(system, kAudioHardwarePropertyDevices) }

    static func defaultOutputDevice() -> AudioObjectID? {
        value(system, kAudioHardwarePropertyDefaultOutputDevice, initial: AudioObjectID(kAudioObjectUnknown))
    }

    static func streams(_ id: AudioObjectID, input: Bool) -> [AudioObjectID] {
        objects(id, kAudioDevicePropertyStreams, input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput)
    }

    static func nominalSampleRate(_ id: AudioObjectID) -> Double? {
        value(id, kAudioDevicePropertyNominalSampleRate, initial: Float64(0))
    }

    /// The HAL "process object" for a PID; needed to exclude ourselves from the tap.
    static func processObject(pid: pid_t) -> AudioObjectID {
        var a = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var p = pid
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = AudioObjectGetPropertyData(system, &a, UInt32(MemoryLayout<pid_t>.size), &p, &size, &obj)
        return st == noErr ? obj : AudioObjectID(kAudioObjectUnknown)
    }

    /// Whether the device exposes any output volume control that macOS (and the volume keys) could use.
    static func outputVolumeControls(_ id: AudioObjectID) -> [String] {
        var found: [String] = []
        for el: UInt32 in 0...8 {
            for (sel, label) in [(kAudioDevicePropertyVolumeScalar, "VolumeScalar"),
                                 (kAudioDevicePropertyMute, "Mute"),
                                 (kAudioHardwareServiceDeviceProperty_VirtualMainVolume, "VirtualMainVolume")] {
                var a = address(sel, kAudioObjectPropertyScopeOutput, el)
                guard AudioObjectHasProperty(id, &a) else { continue }
                var settable: DarwinBoolean = false
                AudioObjectIsPropertySettable(id, &a, &settable)
                found.append("\(label)[el \(el)]\(settable.boolValue ? " (settable)" : " (read-only)")")
            }
        }
        return found
    }
}

/// The Scarlett Solo as Core Audio sees it.
struct ScarlettOutput: Equatable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let serial: String?

    static func find() -> ScarlettOutput? {
        for id in CA.devices() {
            guard let uid = CA.string(id, kAudioDevicePropertyDeviceUID),
                  let name = CA.string(id, kAudioObjectPropertyName),
                  ScarlettModel.isFocusriteSoloUID(uid, name: name),
                  CA.value(id, kAudioDevicePropertyTransportType, initial: UInt32(0)) == kAudioDeviceTransportTypeUSB,
                  !CA.streams(id, input: false).isEmpty
            else { continue }
            return ScarlettOutput(id: id, uid: uid, name: name, serial: ScarlettModel.serial(fromCoreAudioUID: uid))
        }
        return nil
    }
}

/// USB descriptor info from the IORegistry (read-only).
struct USBDeviceInfo {
    let vendorID: Int
    let productID: Int
    let bcdDevice: Int
    let name: String
    let serial: String?

    var modelDescription: String { ScarlettModel.describe(vendorID: vendorID, productID: productID) }

    static func focusriteDevices() -> [USBDeviceInfo] {
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var result: [USBDeviceInfo] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            func prop(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            let vendor = (prop("idVendor") as? NSNumber)?.intValue ?? 0
            guard vendor == ScarlettModel.focusriteVendorID else { continue }
            result.append(USBDeviceInfo(
                vendorID: vendor,
                productID: (prop("idProduct") as? NSNumber)?.intValue ?? 0,
                bcdDevice: (prop("bcdDevice") as? NSNumber)?.intValue ?? 0,
                name: prop("USB Product Name") as? String ?? "?",
                serial: prop("USB Serial Number") as? String))
        }
        return result
    }

    /// The USB device backing a Core Audio device, matched by serial number.
    static func matching(_ output: ScarlettOutput) -> USBDeviceInfo? {
        let all = focusriteDevices()
        if let s = output.serial, let m = all.first(where: { $0.serial == s }) { return m }
        return all.count == 1 ? all[0] : nil
    }
}
