import Cocoa
import Combine

@MainActor
public final class HotkeyMonitor {
    /// `.startHold` fires immediately on key press so recording can begin without
    /// losing the first syllables. If the key is released before `holdThresholdMs`
    /// the press is treated as an accidental tap and `.cancelHold` follows instead
    /// of `.endHold`.
    public enum Event { case startHold; case endHold; case cancelHold }
    public let events = PassthroughSubject<Event, Never>()

    private var eventTap: CFMachPort?
    private var retryScheduled = false
    private var tapFailed = false
    private var runLoopSource: CFRunLoopSource?
    private var holdStartedAt: Date?
    /// The binding whose press started the current hold; only its release ends it.
    private var holdBinding: HotkeyBinding?
    /// Copy of the keyDown a `.key` hold swallowed; re-posted if the press turns out to be a tap.
    private var swallowedKeyDown: CGEvent?
    /// Polls live session key/modifier state while a hold is active so a lost key-up
    /// (sleep, secure input) ends the hold instead of recording forever.
    private var pollTimer: Timer?
    var isKeyDown: (CGKeyCode) -> Bool = { CGEventSource.keyState(.combinedSessionState, key: $0) }
    var modifierFlags: () -> UInt64 = { CGEventSource.flagsState(.combinedSessionState).rawValue }
    var pollInterval: TimeInterval = 0.25

    /// Marks events this monitor re-posts (and the text TextInserter types) so the tap lets them through.
    nonisolated static let repostMarker: Int64 = 0x48534B /* "HSK" */
    /// Tests swap this out so they never type into the real session.
    var repost: (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) }

    /// Set while Preferences is capturing a new binding: events pass through
    /// untouched so pressing the current hotkey doesn't start a dictation and
    /// still reaches the recorder. Main thread only (the tap runs on the main run loop).
    public static var isPaused = false

    /// While paused, keyDowns seen by the tap go here as (keyCode, flags); return true to swallow.
    public static var recorderKeyDown: ((UInt16, UInt64) -> Bool)?

    private let prefs: PreferencesStore
    public init(prefs: PreferencesStore = .shared) { self.prefs = prefs }

    public func start() {
        guard eventTap == nil else { return }
        let types: [CGEventType] = [
            .flagsChanged, .keyDown, .keyUp,
            // ⌘-click, ⌥-drag: a held modifier is part of a mouse action, not a dictation.
            .leftMouseDown, .rightMouseDown, .otherMouseDown,
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo = userInfo else { return Unmanaged.passUnretained(event) }
                // The tap's run loop source sits on the main run loop, so this runs on main.
                // Returns whether to drop the event (keeps the non-Sendable CGEvent out of the result).
                nonisolated(unsafe) let event = event
                let consume = MainActor.assumeIsolated { () -> Bool in
                    let this = Unmanaged<HotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                        // macOS disables the tap if the main thread stalls; without this
                        // the hotkey stays dead until relaunch.
                        pttLog("HotkeyMonitor: event tap disabled (\(type.rawValue)) — re-enabling")
                        if let tap = this.eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
                        return false
                    }
                    return this.handle(event: event, type: type)
                }
                return consume ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: selfPtr
        )
        guard let tap else {
            // Without Accessibility the tap can't be created. Keep trying, so the
            // hotkey works as soon as the permission is granted, without a relaunch.
            if !tapFailed {
                pttLog("HotkeyMonitor: failed to create event tap (missing Accessibility permission?) — retrying every 2 s")
            }
            tapFailed = true
            guard !retryScheduled else { return }
            retryScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.retryScheduled = false
                self?.start()
            }
            return
        }
        if tapFailed { pttLog("HotkeyMonitor: event tap created") }
        tapFailed = false
        self.eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    public func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let src = runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        }
        eventTap = nil
        runLoopSource = nil
        resetHold()
    }

    /// Returns true if the event should be consumed (dropped).
    func handle(event: CGEvent, type: CGEventType) -> Bool {
        if event.getIntegerValueField(.eventSourceUserData) == Self.repostMarker { return false }
        if Self.isPaused {
            // A hold in progress when capture began would never see its release.
            cancelHold()
            if type == .keyDown, NSApp.isActive, let hook = Self.recorderKeyDown {
                return hook(UInt16(event.getIntegerValueField(.keyboardEventKeycode)), event.flags.rawValue)
            }
            return false
        }
        if let active = holdBinding { return handle(event: event, type: type, binding: active) }
        for binding in prefs.activeHotkeys {
            let consumed = handle(event: event, type: type, binding: binding)
            if consumed || holdBinding != nil { return consumed }
        }
        return false
    }

    func handle(event: CGEvent, type: CGEventType, binding: HotkeyBinding) -> Bool {
        switch binding.kind {
        case .modifier:
            if type == .flagsChanged {
                handleModifier(event: event, binding: binding)
            } else if Self.cancelsModifierHold(type) && holdBinding == binding {
                // ⌥+letter, ⌘C, ⌘-click and the like: the modifier is part of a shortcut, not a dictation.
                cancelHold()
            }
            return false
        case .key:
            return handleKey(event: event, type: type, binding: binding)
        }
    }

    private static func cancelsModifierHold(_ type: CGEventType) -> Bool {
        type == .keyDown || type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
    }

    func handleModifier(event: CGEvent, binding: HotkeyBinding) {
        let flags = event.flags.rawValue
        let ourKeyDown = (flags & binding.deviceBit) == binding.deviceBit
        let otherGeneralMods = flags & HotkeyBinding.allGeneralMods & ~binding.mods
        if ourKeyDown && otherGeneralMods != 0 { return }

        if ourKeyDown && holdStartedAt == nil {
            beginHold(binding)
        } else if !ourKeyDown && holdBinding == binding {
            endOrCancel()
        }
    }

    func handleKey(event: CGEvent, type: CGEventType, binding: HotkeyBinding) -> Bool {
        guard type == .keyDown || type == .keyUp else { return false }
        let kc = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        guard kc == binding.keyCode else { return false }
        let flags = event.flags.rawValue
        let currentMods = flags & HotkeyBinding.allGeneralMods
        if type == .keyDown {
            // Swallow key-repeat while this `.key` hold is active, even if modifiers changed.
            if holdBinding == binding, event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                return true
            }
            guard currentMods == binding.mods else { return false }
            if holdStartedAt == nil {
                beginHold(binding)
                swallowedKeyDown = event.copy()
            }
            return true
        } else {
            // Only swallow the keyUp that ends our hold — e.g. with ⌥Space bound, a
            // plain Space keyUp must still reach the focused app.
            guard holdBinding == binding else { return false }
            let keyDown = swallowedKeyDown
            if !endOrCancel(), let keyDown, let keyUp = event.copy() {
                // A tap: give the focused app the keystroke it would have got without us.
                for e in [keyDown, keyUp] {
                    e.setIntegerValueField(.eventSourceUserData, value: Self.repostMarker)
                    repost(e)
                }
            }
            return true
        }
    }

    private func beginHold(_ binding: HotkeyBinding) {
        holdStartedAt = Date()
        holdBinding = binding
        events.send(.startHold)
        if pollInterval > 0 {
            pollTimer?.invalidate()
            pollTimer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in self?.checkKeyStillDown() }
            }
        }
    }

    func checkKeyStillDown() {
        guard let binding = holdBinding else { pollTimer?.invalidate(); pollTimer = nil; return }
        switch binding.kind {
        case .modifier:
            let flags = modifierFlags()
            if (flags & binding.deviceBit) != binding.deviceBit {
                pttLog("HotkeyMonitor: key-up missed for \(binding.label) (flags=0x\(String(flags, radix: 16))) — ending hold")
                endOrCancel()
            }
        case .key:
            let code = CGKeyCode(binding.keyCode)
            if !isKeyDown(code) {
                pttLog("HotkeyMonitor: key-up missed for \(binding.label) (keyCode=\(code)) — ending hold")
                endOrCancel()
            }
        }
    }

    /// Returns true if the hold was long enough to count as a dictation.
    @discardableResult
    private func endOrCancel() -> Bool {
        guard let startedAt = holdStartedAt else { return false }
        resetHold()
        let heldMs = Date().timeIntervalSince(startedAt) * 1000.0
        let long = heldMs >= Double(prefs.holdThresholdMs)
        events.send(long ? .endHold : .cancelHold)
        return long
    }

    private func cancelHold() {
        guard holdStartedAt != nil else { return }
        resetHold()
        events.send(.cancelHold)
    }

    private func resetHold() {
        pollTimer?.invalidate()
        pollTimer = nil
        holdStartedAt = nil
        holdBinding = nil
        swallowedKeyDown = nil
    }
}
