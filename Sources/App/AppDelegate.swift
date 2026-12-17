import AppKit
import CoreAudio
import os

private let log = Logger(subsystem: "com.skydive.ScarlettVolume", category: "app")

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let defaults = UserDefaults.standard
    private let engine = VolumeEngine()
    private let keys = KeyInterceptor()
    private let hud = VolumeHUD()

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let detailLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let sliderItem = NSMenuItem()
    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let sliderLabel = NSTextField(labelWithString: "")
    private let muteItem = NSMenuItem(title: "Mute", action: #selector(toggleMute), keyEquivalent: "")
    private let enableItem = NSMenuItem(title: "Control Scarlett Volume", action: #selector(toggleEnabled), keyEquivalent: "")
    private let keysItem = NSMenuItem(title: "Use Keyboard Volume Keys", action: #selector(toggleKeys), keyEquivalent: "")
    private let keysHint = NSMenuItem(title: "", action: nil, keyEquivalent: "")

    // Persisted settings.
    private var level: Double { didSet { defaults.set(level, forKey: "level") } }
    private var muted: Bool { didSet { defaults.set(muted, forKey: "muted") } }
    private var enabled: Bool { didSet { defaults.set(enabled, forKey: Self.enabledKey) } }
    /// v2 = output-only design. A new key, so this build starts OFF regardless of older builds' settings.
    private static let enabledKey = "controlEnabled.v2"
    private var keysEnabled: Bool { didSet { defaults.set(keysEnabled, forKey: "keysEnabled") } }

    private var scarlett: ScarlettOutput?
    private var lastError: String?
    private var reconcilePending = false
    private var trustPollTimer: Timer?
    private var deviceListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var watchedDeviceListener: (AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)?

    override init() {
        defaults.register(defaults: ["level": 0.75, "muted": false, Self.enabledKey: false, "keysEnabled": false])
        level = VolumeCurve.clamp(defaults.double(forKey: "level"))
        muted = defaults.bool(forKey: "muted")
        enabled = defaults.bool(forKey: Self.enabledKey)       // off on first launch: nothing happens until you opt in
        keysEnabled = defaults.bool(forKey: "keysEnabled")
        super.init()
    }

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        keys.handler = { [weak self] event, modifiers in self?.handleKey(event, modifiers) ?? false }
        addSystemListeners()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didWake),
                                                          name: NSWorkspace.didWakeNotification, object: nil)
        if keysEnabled && KeyInterceptor.isTrusted { keys.start() }   // never prompts on launch
        applyGain()
        reconcile()
    }

    func applicationWillTerminate(_ notification: Notification) {
        keys.stop()
        engine.stop()
    }

    @objc private func didWake() {
        restartEngine(reason: "wake")
    }

    /// Rebuild the audio path without a gap: the new tap exists before the old one is
    /// removed, so the direct full-level path is never exposed. On failure the old
    /// session keeps running (fail quiet) and the error is shown.
    private func restartEngine(reason: String) {
        guard engine.isRunning else { scheduleReconcile(); return }
        log.info("restarting engine (\(reason, privacy: .public))")
        do {
            try engine.restart()
            lastError = nil
            scheduleHealthCheck()
        } catch {
            lastError = "Restart after \(reason) failed; kept previous session: \(error)"
        }
        refreshUI()
    }

    // MARK: Device state

    private func addSystemListeners() {
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var address = CA.address(selector)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.scheduleReconcile() }
            if AudioObjectAddPropertyListenerBlock(CA.system, &address, .main, block) == noErr {
                deviceListeners.append((CA.system, address, block))
            }
        }
    }

    /// Restart the engine if the Scarlett's sample rate changes (stream formats change).
    private func watchDevice(_ id: AudioObjectID?) {
        if let (old, address, block) = watchedDeviceListener {
            if old == id { return }
            var a = address
            AudioObjectRemovePropertyListenerBlock(old, &a, .main, block)
            watchedDeviceListener = nil
        }
        guard let id else { return }
        var address = CA.address(kAudioDevicePropertyNominalSampleRate)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.restartEngine(reason: "sample-rate change")
        }
        if AudioObjectAddPropertyListenerBlock(id, &address, .main, block) == noErr {
            watchedDeviceListener = (id, address, block)
        }
    }

    /// Coalesces bursts of HAL notifications into one reconcile on the next main-loop
    /// turn. No added delay, so a re-plugged Scarlett is tapped as soon as possible.
    private func scheduleReconcile() {
        guard !reconcilePending else { return }
        reconcilePending = true
        DispatchQueue.main.async { [weak self] in
            self?.reconcilePending = false
            self?.reconcile()
        }
    }

    /// Bring the engine in line with settings + hardware presence.
    private func reconcile() {
        let found = ScarlettOutput.find()
        scarlett = found
        watchDevice(found?.id)

        if enabled, let s = found {
            if !engine.isRunning || engine.deviceUID != s.uid {
                // start() is make-before-break: when switching UIDs the old session stays
                // until the new one is running; on failure the old one is kept.
                do {
                    applyGain()
                    try engine.start(deviceUID: s.uid)
                    lastError = nil
                    scheduleHealthCheck()
                } catch {
                    lastError = String(describing: error)
                }
            }
        } else {
            engine.stop()
            if found == nil { lastError = nil }
        }
        refreshUI()
    }

    private func scheduleHealthCheck() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.engine.isRunning else { return }
            let st = self.engine.stats
            // Fail-quiet: in both cases the tap keeps the direct path muted. Report, don't unmute.
            if st.renderCallbacks == 0 {
                self.lastError = "Output to the Scarlett isn't running (silent). Turn control off to return to knob level, or check Diagnostics."
            } else if st.inputCallbacks == 0 {
                self.lastError = "Tap isn't delivering audio (silent). Turn control off to return to knob level, or check Diagnostics."
            } else if st.formatMismatches > 0 {
                self.lastError = "Tap format changed unexpectedly (silent). Turn control off and on."
            } else {
                return
            }
            self.refreshUI()
        }
    }

    private func applyGain() {
        engine.setGain(muted ? 0 : VolumeCurve.gain(forLevel: level))
    }

    private var scarlettIsDefaultOutput: Bool {
        guard let s = scarlett else { return false }
        return CA.defaultOutputDevice() == s.id
    }

    // MARK: Keys

    /// Returns true to swallow the key. Only acts while we are actually controlling
    /// the Scarlett AND it is the current default output; otherwise macOS keeps the keys.
    private func handleKey(_ event: MediaKeyEvent, _ modifiers: NSEvent.ModifierFlags) -> Bool {
        guard enabled, engine.isRunning, scarlettIsDefaultOutput else { return false }
        guard event.isDown else { return true }   // swallow key-up too
        let fine = modifiers.contains(.shift) && modifiers.contains(.option)
        switch event.action {
        case .volumeUp:
            muted = false
            level = VolumeCurve.step(level, up: true, fine: fine)
        case .volumeDown:
            level = VolumeCurve.step(level, up: false, fine: fine)
        case .mute:
            if !event.isRepeat { muted.toggle() }
        }
        applyGain()
        hud.show(level: level, muted: muted)
        refreshUI()
        return true
    }

    private func startTrustPolling() {
        trustPollTimer?.invalidate()
        var remaining = 120
        trustPollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            remaining -= 1
            if KeyInterceptor.isTrusted, self.keysEnabled {
                self.keys.start()
                t.invalidate()
                self.refreshUI()
            } else if remaining <= 0 || !self.keysEnabled {
                t.invalidate()
            }
        }
    }

    // MARK: Menu

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        menu.autoenablesItems = false

        statusLine.isEnabled = false
        detailLine.isEnabled = false

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 46))
        slider.frame = NSRect(x: 18, y: 18, width: 224, height: 22)
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(sliderMoved)
        sliderLabel.frame = NSRect(x: 18, y: 2, width: 224, height: 16)
        sliderLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        sliderLabel.textColor = .secondaryLabelColor
        container.addSubview(slider)
        container.addSubview(sliderLabel)
        sliderItem.view = container

        keysHint.isEnabled = false
        [muteItem, enableItem, keysItem].forEach { $0.target = self }

        menu.addItem(statusLine)
        menu.addItem(detailLine)
        menu.addItem(.separator())
        menu.addItem(sliderItem)
        menu.addItem(muteItem)
        menu.addItem(.separator())
        menu.addItem(enableItem)
        menu.addItem(keysItem)
        menu.addItem(keysHint)
        menu.addItem(.separator())
        let diag = NSMenuItem(title: "Diagnostics…", action: #selector(showDiagnostics), keyEquivalent: "")
        diag.target = self
        menu.addItem(diag)
        let privacy = NSMenuItem(title: "Open Privacy & Security Settings…", action: #selector(openPrivacy), keyEquivalent: "")
        privacy.target = self
        menu.addItem(privacy)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit (audio returns to knob level)", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        statusItem.menu = menu
        refreshUI()
    }

    func menuWillOpen(_ menu: NSMenu) { refreshUI() }

    private func refreshUI() {
        let active = enabled && engine.isRunning
        statusItem?.button?.image = NSImage(systemSymbolName: active ? VolumeHUD.symbol(level: level, muted: muted)
                                                                     : "speaker.badge.exclamationmark",
                                            accessibilityDescription: "Scarlett volume")
        statusItem?.button?.appearsDisabled = !active

        if let error = lastError {
            statusLine.title = "⚠︎ Not controlling volume"
            detailLine.title = error.count > 70 ? String(error.prefix(70)) + "…" : error
            detailLine.toolTip = error
            detailLine.isHidden = false
        } else if scarlett == nil {
            statusLine.title = "Scarlett Solo not connected"
            detailLine.isHidden = true
        } else if !enabled {
            statusLine.title = "Off: Scarlett at hardware knob level"
            detailLine.isHidden = true
        } else {
            statusLine.title = "Controlling Scarlett Solo"
            detailLine.title = scarlettIsDefaultOutput ? "Scarlett is the default output" : "Scarlett is not the default output (keys left to macOS)"
            detailLine.isHidden = false
        }

        slider.doubleValue = level
        slider.isEnabled = enabled
        sliderLabel.stringValue = VolumeCurve.describe(level: level, muted: muted)
        muteItem.state = muted ? .on : .off
        muteItem.isEnabled = enabled
        enableItem.state = enabled ? .on : .off
        keysItem.state = keysEnabled ? .on : .off

        if keysEnabled && !KeyInterceptor.isTrusted {
            keysHint.title = "Volume keys need Accessibility permission"
            keysHint.isHidden = false
        } else if keysEnabled && !keys.isRunning {
            keysHint.title = "Volume keys: event tap unavailable"
            keysHint.isHidden = false
        } else {
            keysHint.isHidden = true
        }
    }

    @objc private func sliderMoved() {
        level = slider.doubleValue
        if muted && level > 0 { muted = false }
        applyGain()
        sliderLabel.stringValue = VolumeCurve.describe(level: level, muted: muted)
        muteItem.state = muted ? .on : .off
        statusItem.button?.image = NSImage(systemSymbolName: VolumeHUD.symbol(level: level, muted: muted),
                                           accessibilityDescription: "Scarlett volume")
    }

    @objc private func toggleMute() {
        muted.toggle()
        applyGain()
        refreshUI()
    }

    @objc private func toggleEnabled() {
        if enabled {
            // Turning off removes the attenuation: warn if that makes things louder.
            if !(level >= 1 && !muted) {
                let alert = NSAlert()
                alert.messageText = "Turn off Scarlett volume control?"
                alert.informativeText = "Audio to the Scarlett will return to full level, set only by the hardware knob. Currently attenuated to \(VolumeCurve.describe(level: level, muted: muted))."
                alert.addButton(withTitle: "Turn Off")
                alert.addButton(withTitle: "Cancel")
                NSApp.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            enabled = false
        } else {
            enabled = true   // first start triggers the macOS "System Audio Recording" prompt
        }
        lastError = nil
        reconcile()
    }

    @objc private func toggleKeys() {
        keysEnabled.toggle()
        if keysEnabled {
            if KeyInterceptor.isTrusted {
                keys.start()
            } else {
                KeyInterceptor.requestTrust()   // user-initiated: shows the macOS prompt
                startTrustPolling()
            }
        } else {
            keys.stop()
        }
        refreshUI()
    }

    @objc private func showDiagnostics() {
        var text = Probe.report()
        text += "\n\nEngine\n"
        text += "  enabled: \(enabled), running: \(engine.isRunning)\n"
        let st = engine.stats
        text += "  tap callbacks: \(st.inputCallbacks), output callbacks: \(st.renderCallbacks)\n"
        text += String(format: "  format: %d ch @ %.0f Hz, buffered %d frames (prime %d = %.1f ms)\n",
                       st.channels, st.sampleRate, st.bufferedFrames, st.primeFrames,
                       st.sampleRate > 0 ? Double(st.primeFrames) / st.sampleRate * 1000 : 0)
        text += "  underruns: \(st.underruns), overflow frames: \(st.overflowFrames), resyncs: \(st.resyncs), format mismatches: \(st.formatMismatches)\n"
        let peak = engine.takeInputPeak()
        let peakText = peak > 0 ? String(format: "%.1f dBFS", 20 * log10(peak)) : "silence"
        text += "  tap input peak since last check: \(peakText)\n"
        text += "  level: \(VolumeCurve.describe(level: level, muted: muted))\n"
        text += "  volume keys: \(keysEnabled ? (keys.isRunning ? "active" : "enabled, not running") : "off"), Accessibility trusted: \(KeyInterceptor.isTrusted)\n"
        if let e = lastError { text += "  last error: \(e)\n" }
        if engine.isRunning && peak == 0 {
            text += "\nIf audio is playing but the peak shows silence, macOS is probably withholding System Audio Recording permission for this app."
        }
        let alert = NSAlert()
        alert.messageText = "Scarlett Volume Diagnostics"
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Copy")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    @objc private func openPrivacy() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }
}
