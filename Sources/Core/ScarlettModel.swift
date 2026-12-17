import Foundation

/// Identification of Focusrite Scarlett hardware by USB IDs.
/// Product IDs per the Linux kernel's Scarlett Gen 2/3/4 mixer driver (sound/usb/mixer_scarlett2.c).
public enum ScarlettModel {
    public static let focusriteVendorID = 0x1235

    static let known: [Int: (name: String, generation: Int)] = [
        0x8210: ("Scarlett 2i2", 3),
        0x8211: ("Scarlett Solo", 3),
        0x8218: ("Scarlett Solo", 4),
        0x8219: ("Scarlett 2i2", 4),
        0x821A: ("Scarlett 4i4", 4),
    ]

    public static func describe(vendorID: Int, productID: Int) -> String {
        guard vendorID == focusriteVendorID else {
            return String(format: "Not Focusrite (%04x:%04x)", vendorID, productID)
        }
        if let m = known[productID] {
            return "\(m.name) \(ordinal(m.generation)) Gen"
        }
        return String(format: "Focusrite device, unrecognized product 0x%04x", productID)
    }

    public static func isSoloGen3(vendorID: Int, productID: Int) -> Bool {
        vendorID == focusriteVendorID && productID == 0x8211
    }

    /// Core Audio UIDs for Apple's USB audio driver look like
    /// "AppleUSBAudioEngine:Focusrite:Scarlett Solo USB:<serial>:1,2".
    public static func serial(fromCoreAudioUID uid: String) -> String? {
        let parts = uid.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 4, parts[0] == "AppleUSBAudioEngine" else { return nil }
        let s = String(parts[3])
        return s.isEmpty ? nil : s
    }

    public static func isFocusriteSoloUID(_ uid: String, name: String) -> Bool {
        uid.hasPrefix("AppleUSBAudioEngine:Focusrite:") && name.contains("Scarlett Solo")
    }

    static func ordinal(_ n: Int) -> String {
        switch n { case 1: return "1st"; case 2: return "2nd"; case 3: return "3rd"; default: return "\(n)th" }
    }
}
