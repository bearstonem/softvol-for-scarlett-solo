import Foundation

public enum MediaKeyAction: Equatable {
    case volumeUp, volumeDown, mute
}

public struct MediaKeyEvent: Equatable {
    public let action: MediaKeyAction
    public let isDown: Bool
    public let isRepeat: Bool
}

/// Decodes the NSSystemDefined (type 14), subtype 8 ("aux control button") events
/// that the keyboard's volume keys produce.
public enum MediaKeyDecoder {
    public static let systemDefinedEventType: UInt32 = 14
    public static let auxControlButtonSubtype = 8

    // From IOKit/hidsystem/ev_keymap.h
    static let NX_KEYTYPE_SOUND_UP = 0
    static let NX_KEYTYPE_SOUND_DOWN = 1
    static let NX_KEYTYPE_MUTE = 7

    public static func decode(subtype: Int, data1: Int) -> MediaKeyEvent? {
        guard subtype == auxControlButtonSubtype else { return nil }
        let keyCode = (data1 & 0xFFFF_0000) >> 16
        let flags = data1 & 0xFFFF
        let state = (flags & 0xFF00) >> 8   // 0xA = down, 0xB = up
        let action: MediaKeyAction
        switch keyCode {
        case NX_KEYTYPE_SOUND_UP: action = .volumeUp
        case NX_KEYTYPE_SOUND_DOWN: action = .volumeDown
        case NX_KEYTYPE_MUTE: action = .mute
        default: return nil
        }
        guard state == 0xA || state == 0xB else { return nil }
        return MediaKeyEvent(action: action, isDown: state == 0xA, isRepeat: (flags & 0x1) == 1)
    }

    /// Builds data1 the way the system does; used by tests.
    public static func encode(keyCode: Int, down: Bool, isRepeat: Bool = false) -> Int {
        (keyCode << 16) | ((down ? 0xA : 0xB) << 8) | (isRepeat ? 1 : 0)
    }
}
