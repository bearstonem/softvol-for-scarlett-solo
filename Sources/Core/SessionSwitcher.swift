import Foundation

/// One live tap + aggregate + IOProc. A session is created already running, with gain 0.
public protocol AudioSession: AnyObject {
    var deviceUID: String { get }
    func setGain(_ gain: Float)
    func invalidate()
}

/// Make-before-break session management, so a restart never leaves the Scarlett without
/// a tap muting the direct (full-level) path:
///
///  1. create the new session (it mutes the direct path as soon as its tap exists; gain 0)
///  2. silence the old session; both are now muted, so at worst there's a short dip
///  3. after `handoverDelay`, tear down the old session and bring the new one to the target gain
///
/// If creating the new session fails, the old session is left running untouched ("fail quiet").
/// Only `stop()` returns audio to the hardware knob level.
public final class SessionSwitcher<Session: AudioSession> {
    public typealias Factory = (String) throws -> Session
    public typealias Scheduler = (TimeInterval, @escaping () -> Void) -> Void

    public static var defaultHandoverDelay: TimeInterval { 0.1 }

    public private(set) var current: Session?
    public private(set) var retiring: [Session] = []
    public let handoverDelay: TimeInterval
    private let make: Factory
    private let schedule: Scheduler

    /// Gain applied to the current session (held back while a handover is in progress).
    public var targetGain: Float = 0 {
        didSet { if retiring.isEmpty { current?.setGain(targetGain) } }
    }

    public var isHandingOver: Bool { !retiring.isEmpty }

    public init(handoverDelay: TimeInterval = SessionSwitcher.defaultHandoverDelay,
                make: @escaping Factory, schedule: @escaping Scheduler) {
        self.handoverDelay = handoverDelay
        self.make = make
        self.schedule = schedule
    }

    /// Starts (or restarts) a session for `deviceUID` using make-before-break.
    public func start(deviceUID: String) throws {
        let fresh = try make(deviceUID)     // on throw: nothing changed, the old session keeps running
        fresh.setGain(0)
        guard let old = current else {
            current = fresh
            fresh.setGain(targetGain)
            return
        }
        old.setGain(0)
        retiring.append(old)
        current = fresh
        schedule(handoverDelay) { [weak self] in self?.finishHandover() }
    }

    /// Restarts the current device's session (wake, format change). No-op if not running.
    public func restart() throws {
        guard let uid = current?.deviceUID else { return }
        try start(deviceUID: uid)
    }

    func finishHandover() {
        guard !retiring.isEmpty else { return }
        let old = retiring
        retiring = []
        old.forEach { $0.invalidate() }   // the new session's tap is already muting the direct path
        current?.setGain(targetGain)
    }

    /// Deliberate stop: audio returns to the normal path at the hardware knob level.
    public func stop() {
        retiring.forEach { $0.invalidate() }
        retiring = []
        current?.invalidate()
        current = nil
    }
}
