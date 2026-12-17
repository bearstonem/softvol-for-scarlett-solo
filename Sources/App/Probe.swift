import ApplicationServices
import CoreAudio
import Foundation

/// Read-only hardware/environment report. Creates no taps or devices, changes nothing.
enum Probe {
    static func report() -> String {
        var out: [String] = []
        let v = ProcessInfo.processInfo.operatingSystemVersion
        out.append("macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)")

        out.append("\nUSB (Focusrite, VID 0x1235)")
        let usb = USBDeviceInfo.focusriteDevices()
        if usb.isEmpty { out.append("  none found") }
        for d in usb {
            out.append(String(format: "  %@  %04x:%04x  bcdDevice 0x%04x  → %@",
                              d.name, d.vendorID, d.productID, d.bcdDevice, d.modelDescription))
        }

        out.append("\nCore Audio")
        let defaultOut = CA.defaultOutputDevice()
        guard let s = ScarlettOutput.find() else {
            out.append("  Scarlett Solo output device: NOT FOUND")
            return out.joined(separator: "\n")
        }
        out.append("  device: \(s.name) (id \(s.id))\(defaultOut == s.id ? "  [default output]" : "")")
        out.append("  uid: \(s.uid)")
        if let rate = CA.nominalSampleRate(s.id) { out.append("  sample rate: \(Int(rate)) Hz") }
        out.append("  streams: \(CA.streams(s.id, input: false).count) output, \(CA.streams(s.id, input: true).count) input")
        let controls = CA.outputVolumeControls(s.id)
        out.append("  output volume controls: \(controls.isEmpty ? "none (macOS volume/keys cannot control it)" : controls.joined(separator: ", "))")

        if let match = USBDeviceInfo.matching(s) {
            let gen3 = ScarlettModel.isSoloGen3(vendorID: match.vendorID, productID: match.productID)
            out.append("  USB match by serial: \(match.modelDescription)\(gen3 ? " ✓" : "")")
        } else {
            out.append("  USB match by serial: not found")
        }

        let me = CA.processObject(pid: getpid())
        out.append("\nThis process")
        out.append("  Core Audio process object: \(me == kAudioObjectUnknown ? "UNKNOWN (engine would refuse to start)" : "\(me)")")
        out.append("  Accessibility trusted (volume keys): \(AXIsProcessTrusted())")
        return out.joined(separator: "\n")
    }
}
