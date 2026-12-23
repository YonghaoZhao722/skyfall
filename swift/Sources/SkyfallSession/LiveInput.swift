import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SkyfallCore

// ---------------------------------------------------------------------------
// Round 12: live input primitives
//
// Every event Skyfall posts is tagged with `SKYFALL_EVENT_TAG` and comes from
// its own `CGEventSource` so physical and synthetic events can be told apart.
// Confirmation accepts only untagged hardware events from the HID system
// state source.
// ---------------------------------------------------------------------------

/// Fixed `eventSourceUserData` value carried by every event Skyfall posts.
public let LIVE_MAX_ACTIONS_PER_REQUEST = 20
public let SKYFALL_EVENT_TAG: Int64 = 0x534B5946

/// The source-state id physical hardware events carry (`kCGEventSourceStateHIDSystemState`).
public let SKYFALL_HID_EVENT_SOURCE_STATE: Int32 = CGEventSourceStateID.hidSystemState.rawValue

/// One input Skyfall is currently holding down.
public enum HeldInput: Sendable, Equatable, Hashable {
    case key(code: CGKeyCode, flagsRaw: UInt64)
    case leftMouse(button: Int64)

    var description: String {
        switch self {
        case .key(let code, _): return "key \(code)"
        case .leftMouse: return "left mouse"
        }
    }
}

/// The posting seam: the real `CGEventPoster` posts CGEvents; tests inject a
/// recording poster so most tests post no real input.
public protocol InputPosting: AnyObject, Sendable {
    func keyDown(_ combo: KeyCombo)
    func keyUp(_ combo: KeyCombo)
    func postText(_ text: String)
    func mouseMove(to point: CGPoint)
    func mouseDown(at point: CGPoint)
    /// Move with the button held.
    func mouseDrag(to point: CGPoint)
    func mouseUp(at point: CGPoint)
    func scroll(direction: Direction, amount: Int, at point: CGPoint?)
}

/// Key codes for the action vocabulary. Named keys are fixed; character keys
/// follow the current keyboard layout, with the US/ANSI table as fallback.
public enum KeyCodes {
    public static func namedKeyCode(for key: String) -> CGKeyCode? {
        switch key.lowercased() {
        case "return", "enter": return 36
        case "escape", "esc": return 53
        case "delete", "backspace": return 51
        case "space", "spacebar": return 49
        case "tab": return 48
        case "up": return 126
        case "down": return 125
        case "left": return 123
        case "right": return 124
        default: return nil
        }
    }

    public static func usKeyCode(for key: String) -> CGKeyCode? {
        usTable[key.lowercased()]
    }

    public static func keyCode(for key: String) -> CGKeyCode? {
        if let named = namedKeyCode(for: key) { return named }
        if key.count == 1, let layout = KeyboardLayout.shared.resolve(key) {
            return layout
        }
        return usKeyCode(for: key)
    }

    private static let usTable: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
            "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
            "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22,
            "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
            "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37,
            "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44,
            "n": 45, "m": 46, ".": 47, "`": 50,
            // Shifted symbols map to their base key (the flags carry the shift).
            "+": 24, "_": 27, "}": 30, "{": 33, "\"": 39, ":": 41, "|": 42,
            "<": 43, "?": 44, ">": 47, "~": 50, "!": 18, "@": 19, "#": 20,
            "$": 21, "%": 23, "^": 22, "&": 26, "*": 28, "(": 25, ")": 29,
        ]

    public static func needsShiftForSymbol(_ key: String) -> Bool {
        ["+", "_", "}", "{", "\"", ":", "|", "<", "?", ">", "~", "!", "@", "#",
         "$", "%", "^", "&", "*", "(", ")"].contains(key)
    }

    public static func flags(for combo: KeyCombo) -> CGEventFlags {
        var flags: CGEventFlags = []
        if combo.modifiers.contains("command") { flags.insert(.maskCommand) }
        if combo.modifiers.contains("shift") { flags.insert(.maskShift) }
        if combo.modifiers.contains("option") { flags.insert(.maskAlternate) }
        if combo.modifiers.contains("control") { flags.insert(.maskControl) }
        if needsShiftForSymbol(combo.key) { flags.insert(.maskShift) }
        if combo.key.count == 1, combo.key == combo.key.uppercased(), combo.key != combo.key.lowercased() {
            flags.insert(.maskShift)
        }
        return flags
    }
}

/// The real poster: every event uses Skyfall's own `CGEventSource` and the
/// fixed `SKYFALL_EVENT_TAG` user-data value.
public final class CGEventPoster: InputPosting, @unchecked Sendable {
    private let source: CGEventSource?
    private let lock = NSLock()
    private var lastMouse = CGPoint.zero

    public init() {
        source = CGEventSource(stateID: .privateState)
    }

    private func tag(_ event: CGEvent?) {
        guard let event else { return }
        event.setIntegerValueField(.eventSourceUserData, value: SKYFALL_EVENT_TAG)
    }

    public func keyDown(_ combo: KeyCombo) {
        guard let code = KeyCodes.keyCode(for: combo.key) else { return }
        let flags = KeyCodes.flags(for: combo)
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)
        event?.flags = flags
        tag(event)
        event?.post(tap: .cghidEventTap)
    }

    public func keyUp(_ combo: KeyCombo) {
        guard let code = KeyCodes.keyCode(for: combo.key) else { return }
        let flags = KeyCodes.flags(for: combo)
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
        event?.flags = flags
        tag(event)
        event?.post(tap: .cghidEventTap)
    }

    public func postText(_ text: String) {
        guard !text.isEmpty else { return }
        for chunk in text.chunkedForUnicodeEvents() {
            let units = Array(chunk.utf16)
            let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
            down?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            tag(down)
            down?.post(tap: .cghidEventTap)
            let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
            up?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            tag(up)
            up?.post(tap: .cghidEventTap)
        }
    }

    public func mouseMove(to point: CGPoint) {
        lock.withLock { lastMouse = point }
        let event = CGEvent(
            mouseEventSource: source, mouseType: .mouseMoved,
            mouseCursorPosition: point, mouseButton: .left
        )
        tag(event)
        event?.post(tap: .cghidEventTap)
    }

    public func mouseDown(at point: CGPoint) {
        lock.withLock { lastMouse = point }
        let event = CGEvent(
            mouseEventSource: source, mouseType: .leftMouseDown,
            mouseCursorPosition: point, mouseButton: .left
        )
        tag(event)
        event?.post(tap: .cghidEventTap)
    }

    public func mouseDrag(to point: CGPoint) {
        let from = lock.withLock { () -> CGPoint in
            defer { lastMouse = point }
            return lastMouse
        }
        let event = CGEvent(
            mouseEventSource: source, mouseType: .leftMouseDragged,
            mouseCursorPosition: point, mouseButton: .left
        )
        event?.setDoubleValueField(.mouseEventDeltaX, value: point.x - from.x)
        event?.setDoubleValueField(.mouseEventDeltaY, value: point.y - from.y)
        event?.setDoubleValueField(.mouseEventPressure, value: 1)
        tag(event)
        event?.post(tap: .cghidEventTap)
    }

    public func mouseUp(at point: CGPoint) {
        lock.withLock { lastMouse = point }
        let event = CGEvent(
            mouseEventSource: source, mouseType: .leftMouseUp,
            mouseCursorPosition: point, mouseButton: .left
        )
        tag(event)
        event?.post(tap: .cghidEventTap)
    }

    public func scroll(direction: Direction, amount: Int, at point: CGPoint?) {
        if let point { mouseMove(to: point) }
        // Use .pixel units — modern apps (Calendar, Safari, etc.) often
        // ignore .line scroll events. One unit pages ~half the height of the
        // window being scrolled, so a single "scroll down" moves about half a
        // page instead of a couple of pixels.
        // Use a combined-session source: some apps reject scroll events
        // from .privateState sources.
        let scrollSource = CGEventSource(stateID: .combinedSessionState) ?? source
        let delta = Int32(max(1, abs(amount)) * Self.scrollPagePixels())
        let wheel = direction == .up ? delta : -delta
        let event = CGEvent(
            scrollWheelEvent2Source: scrollSource, units: .pixel, wheelCount: 1,
            wheel1: wheel, wheel2: 0, wheel3: 0
        )
        // The window server routes a scroll by the event's own location,
        // which defaults to the cursor position at creation - before the
        // mouse move just posted has landed. Without this, a scroll asked
        // for while the pointer rests elsewhere (the usual case for a voice
        // request) goes to whatever is under the old pointer position.
        if let point { event?.location = point }
        tag(event)
        event?.post(tap: .cghidEventTap)
    }

    /// Pixels per scroll unit: 50% of the frontmost window's height, falling
    /// back to the main display's height, then a sane default. Kept at
    /// least 50 px so tiny windows still scroll something. This runs on a
    /// detached task from performLiveAction, so it uses CoreGraphics display
    /// bounds (thread-safe) rather than the AppKit `NSScreen.main`.
    private static func scrollPagePixels() -> Int {
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let screenHeight = (try? mainDisplayPoints()).map { CGFloat($0.1) }
        let height = frontPid.flatMap { frontWindowFrame(pid: $0)?.height }
            ?? screenHeight
            ?? 800
        return Int(max(50, height * 0.5))
    }
}

extension String {
    /// UTF-16-safe chunks (one grapheme per chunk; CGEvents carry up to 20
    /// UTF-16 units and chunking keeps the unicode payload valid).
    fileprivate func chunkedForUnicodeEvents() -> [String] {
        var chunks: [String] = []
        var current = ""
        var units = 0
        for character in self {
            let length = String(character).utf16.count
            if units + length > 20, !current.isEmpty {
                chunks.append(current)
                current = ""
                units = 0
            }
            current.append(character)
            units += length
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}

// MARK: - Event tap

/// One event observed by the listen-only event tap.
public struct TapEvent: Sendable {
    public var type: CGEventType
    public var location: CGPoint
    public var userData: Int64
    public var sourceStateID: Int32
    /// The program that posted the event; 0 for a mouse or a keyboard. Any
    /// program can choose the state above, but macOS fills this in itself.
    public var senderPid: Int64
    public var keyCode: Int64?
    /// The key is held down; this is not a new press.
    public var isRepeat: Bool
    public var timestampMs: Double
    /// How far the mouse went, when the event says so.
    public var movedPt: CGFloat?

    public init(
        type: CGEventType, location: CGPoint = .zero, userData: Int64 = 0,
        sourceStateID: Int32 = SKYFALL_HID_EVENT_SOURCE_STATE, senderPid: Int64 = 0,
        keyCode: Int64? = nil, isRepeat: Bool = false, timestampMs: Double? = nil
    ) {
        self.type = type
        self.location = location
        self.userData = userData
        self.sourceStateID = sourceStateID
        self.senderPid = senderPid
        self.keyCode = keyCode
        self.isRepeat = isRepeat
        self.timestampMs = timestampMs ?? LiveClock.nowMs()
    }

    /// An event as macOS delivered it.
    public init(_ event: CGEvent, type: CGEventType) {
        let isKey = [.keyDown, .keyUp, .flagsChanged].contains(type)
        self.init(
            type: type, location: event.location,
            userData: event.getIntegerValueField(.eventSourceUserData),
            sourceStateID: Int32(event.getIntegerValueField(.eventSourceStateID)),
            senderPid: event.getIntegerValueField(.eventSourceUnixProcessID),
            keyCode: isKey ? event.getIntegerValueField(.keyboardEventKeycode) : nil,
            isRepeat: type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
            timestampMs: event.timestamp > 0 ? Double(event.timestamp) / 1_000_000 : nil
        )
        if type == .mouseMoved || type == .leftMouseDragged {
            let distance = hypot(
                event.getDoubleValueField(.mouseEventDeltaX), event.getDoubleValueField(.mouseEventDeltaY)
            )
            movedPt = distance > 0 ? distance : nil
        }
    }

    /// True when the event was posted by Skyfall itself.
    public var isSkyfallEvent: Bool { userData == SKYFALL_EVENT_TAG }

    /// A physical event: nothing Skyfall tagged.
    public var isPhysical: Bool { !isSkyfallEvent }

    /// From a mouse, a trackpad or a keyboard, not from a program.
    public var isHardware: Bool {
        !isSkyfallEvent && sourceStateID == SKYFALL_HID_EVENT_SOURCE_STATE && senderPid == 0
    }

    public var isPhysicalTakeoverInput: Bool {
        // Takeover is any untagged mouse/key event. Confirmation is stricter
        // and still requires the HID system state source.
        guard isPhysical else { return false }
        switch type {
        case .mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
             .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged,
             .otherMouseDragged, .scrollWheel, .keyDown:
            return true
        default:
            return false
        }
    }
}

/// The event-tap seam: the app installs a listen-only CGEventTap; tests inject
/// `InjectedEventTap`.
public protocol EventTapInstalling: AnyObject, Sendable {
    @discardableResult
    func start(handler: @escaping @Sendable (TapEvent) -> Void) -> Bool
    func stop()
    var isInstalled: Bool { get }
}

/// Listen-only CGEventTap at the session event layer.
public final class CGEventTapMonitor: EventTapInstalling, @unchecked Sendable {
    private let lock = NSLock()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var handler: (@Sendable (TapEvent) -> Void)?

    public init() {}

    public var isInstalled: Bool {
        lock.withLock { tap != nil }
    }

    public func start(handler: @escaping @Sendable (TapEvent) -> Void) -> Bool {
        stop()
        let eventTypes: [CGEventType] = [
            .mouseMoved,
            .leftMouseDown, .leftMouseUp,
            .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .scrollWheel,
            .keyDown,
        ]
        let mask: CGEventMask = eventTypes.reduce(0) { $0 | (1 << $1.rawValue) }
        self.handler = handler
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .listenOnly, eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<CGEventTapMonitor>.fromOpaque(refcon).takeUnretainedValue()
                monitor.observed(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else {
            return false
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            return false
        }
        lock.withLock {
            self.tap = tap
            self.source = source
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    deinit { stop() }

    public func stop() {
        let (tap, source) = lock.withLock { () -> (CFMachPort?, CFRunLoopSource?) in
            let result = (self.tap, self.source)
            self.tap = nil
            self.source = nil
            return result
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            // Invalidating the mach port guarantees the tap can never call
            // back into this monitor again, even if a queued event races
            // with the run-loop source removal. The callback refcon is
            // unretained, so the tap must be dead before the monitor is
            // freed (deinit above) or a session teardown can leave a stale
            // tap messaging freed memory.
            CFMachPortInvalidate(tap)
        }
    }

    private func observed(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = lock.withLock({ self.tap }) { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        lock.withLock { handler }?(TapEvent(event, type: type))
    }
}

/// Test seam: an in-memory event tap the test fires events into.
public final class InjectedEventTap: EventTapInstalling, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (TapEvent) -> Void)?
    private var installed = false
    private var refusing = false

    public init() {}

    public var isInstalled: Bool { lock.withLock { installed } }

    /// Simulate macOS refusing the tap (no Input Monitoring grant).
    public var refuseStart: Bool {
        get { lock.withLock { refusing } }
        set { lock.withLock { refusing = newValue } }
    }

    public func start(handler: @escaping @Sendable (TapEvent) -> Void) -> Bool {
        if refuseStart { return false }
        lock.withLock {
            self.handler = handler
            installed = true
        }
        return true
    }

    public func stop() {
        lock.withLock {
            handler = nil
            installed = false
        }
    }

    /// Deliver one event to the installed handler (synchronously, like the
    /// real tap callback). Returns without doing anything when not installed.
    public func fire(_ event: TapEvent) {
        let callback = lock.withLock { handler }
        callback?(event)
    }

    /// Convenience: an untagged physical-level event (the test's simulation
    /// of hardware input).
    public func firePhysical(type: CGEventType, keyCode: Int64? = nil, location: CGPoint = .zero) {
        fire(TapEvent(
            type: type, location: location, userData: 0,
            sourceStateID: SKYFALL_HID_EVENT_SOURCE_STATE, keyCode: keyCode
        ))
    }
}

/// A monotonic clock in milliseconds.
public enum LiveClock {
    public static func nowMs() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
    }

    public static func uptimeMs() -> Double { nowMs() }
}

/// Tracks the inputs Skyfall currently holds down and releases them all on a
/// pause or global stop. All posts go through the injected `InputPosting`.
public final class LiveInputController: @unchecked Sendable {
    public let poster: InputPosting
    private let lock = NSLock()
    private var heldKeys: [HeldInput: KeyCombo] = [:]
    private var heldButtons: Set<Int64> = []
    private var lastMousePoint = CGPoint.zero

    public init(poster: InputPosting) {
        self.poster = poster
    }

    public var heldInputs: [HeldInput] {
        lock.withLock { Array(heldKeys.keys) + heldButtons.map { .leftMouse(button: $0) } }
    }

    /// Where Skyfall last put the pointer.
    public var mousePoint: CGPoint { lock.withLock { lastMousePoint } }

    /// Put the pointer there at once.
    public func moveMouse(to point: CGPoint) {
        lock.withLock { lastMousePoint = point }
        poster.mouseMove(to: point)
    }

    public func keyDown(_ combo: KeyCombo) {
        guard let code = KeyCodes.keyCode(for: combo.key) else { return }
        let flags = KeyCodes.flags(for: combo)
        let input = HeldInput.key(code: code, flagsRaw: flags.rawValue)
        let newlyHeld = lock.withLock { () -> Bool in
            if heldKeys[input] != nil { return false }
            heldKeys[input] = combo
            return true
        }
        // Already held: posting again would be a second press.
        guard newlyHeld else { return }
        poster.keyDown(combo)
    }

    public func keyUp(_ combo: KeyCombo) {
        guard let code = KeyCodes.keyCode(for: combo.key) else { return }
        let flags = KeyCodes.flags(for: combo)
        let input = HeldInput.key(code: code, flagsRaw: flags.rawValue)
        let wasHeld = lock.withLock { heldKeys.removeValue(forKey: input) != nil }
        if wasHeld { poster.keyUp(combo) }
    }

    public func press(_ combo: KeyCombo) {
        keyDown(combo)
        keyUp(combo)
    }

    public func postText(_ text: String) {
        poster.postText(text)
    }

    public func mouseDown(at point: CGPoint) {
        lock.withLock {
            lastMousePoint = point
            _ = heldButtons.insert(0)
        }
        poster.mouseDown(at: point)
    }

    public func mouseUp(at point: CGPoint) {
        let wasHeld = lock.withLock { () -> Bool in
            lastMousePoint = point
            return heldButtons.remove(0) != nil
        }
        if wasHeld { poster.mouseUp(at: point) }
    }

    /// Glide the cursor to `point` in short steps so the movement is
    /// visible, instead of teleporting. With a fake poster (tests) this is
    /// the same single instant move as before.
    ///
    /// The person may stop or take over on the way: the pointer then stays
    /// where it is once `goesOn` is false. Returns whether it still goes on.
    @discardableResult
    public func easeMouseTo(_ point: CGPoint, while goesOn: () -> Bool = { true }) -> Bool {
        guard poster is CGEventPoster else {
            poster.mouseMove(to: point)
            return goesOn()
        }
        let from = lock.withLock { lastMousePoint }
        let distance = hypot(point.x - from.x, point.y - from.y)
        guard distance > 4 else {
            lock.withLock { lastMousePoint = point }
            return goesOn()
        }
        let steps = 5
        for step in 1...steps {
            guard goesOn() else { return false }
            let t = CGFloat(step) / CGFloat(steps)
            poster.mouseMove(to: CGPoint(
                x: from.x + (point.x - from.x) * t,
                y: from.y + (point.y - from.y) * t
            ))
            if step < steps { Thread.sleep(forTimeInterval: 0.02) }
        }
        lock.withLock { lastMousePoint = point }
        return goesOn()
    }

    /// Returns false, without a click, when `goesOn` is false by the time the
    /// pointer is there. `atOnce` leaves out the way there.
    @discardableResult
    public func click(at point: CGPoint, atOnce: Bool = false, while goesOn: () -> Bool = { true }) -> Bool {
        if atOnce {
            guard goesOn() else { return false }
            moveMouse(to: point)
            guard goesOn() else { return false }
        } else {
            guard easeMouseTo(point, while: goesOn) else { return false }
        }
        mouseDown(at: point)
        mouseUp(at: point)
        return true
    }

    /// Draw each line with the button held. The person may stop or take over
    /// in the middle: the button is let go then. Returns how many lines are
    /// done. `moved` hears where the pointer is, about 60 times a second.
    ///
    /// The person waits for their mouse meanwhile, so this is about as fast as
    /// Notes can follow: with 10 ms before a line, or 12 pt steps, it rounds
    /// corners off.
    public func drag(
        _ lines: [[CGPoint]], moved: (CGPoint) -> Void = { _ in }, while goesOn: () -> Bool = { true }
    ) -> Int {
        var toldAt = 0.0
        let isReal = poster is CGEventPoster
        for (index, line) in lines.enumerated() {
            guard let first = line.first, var last = line.last else { continue }
            moved(first)
            guard goesOn() else { return index }
            moveMouse(to: first)
            guard goesOn() else { return index }
            mouseDown(at: first)
            defer { mouseUp(at: last) }
            // Notes leaves out the start of a line that moves on at once.
            if isReal, line.count > 1 { Thread.sleep(forTimeInterval: 0.035) }
            var from = first
            for point in line.dropFirst() {
                // Apps draw what they see of the way, so it is not skipped.
                let steps = isReal ? max(1, Int((hypot(point.x - from.x, point.y - from.y) / 6).rounded(.up))) : 1
                for step in 1...steps {
                    let t = CGFloat(step) / CGFloat(steps)
                    let next = CGPoint(x: from.x + (point.x - from.x) * t, y: from.y + (point.y - from.y) * t)
                    guard goesOn() else {
                        last = lock.withLock { lastMousePoint }
                        return index
                    }
                    lock.withLock { lastMousePoint = next }
                    poster.mouseDrag(to: next)
                    let now = LiveClock.nowMs()
                    if now - toldAt >= 16 {
                        toldAt = now
                        moved(next)
                    }
                    if isReal { Thread.sleep(forTimeInterval: 0.001) }
                }
                from = point
            }
            moved(last)
            if isReal { Thread.sleep(forTimeInterval: 0.01) }
        }
        return lines.count
    }

    public func scroll(direction: Direction, amount: Int, at point: CGPoint?) {
        poster.scroll(direction: direction, amount: amount, at: point)
    }

    /// Post the matching up event for every key and mouse button Skyfall is
    /// holding; returns what was released. Safe to call from the tap callback.
    @discardableResult
    public func releaseAllHeld() -> [HeldInput] {
        let snapshot = lock.withLock { () -> (keys: [KeyCombo], buttons: Set<Int64>, mouse: CGPoint) in
            let keys = Array(heldKeys.values)
            let buttons = heldButtons
            let mouse = lastMousePoint
            heldKeys.removeAll()
            heldButtons.removeAll()
            return (keys, buttons, mouse)
        }
        let currentMouse = snapshot.mouse
        for combo in snapshot.keys { poster.keyUp(combo) }
        for _ in snapshot.buttons { poster.mouseUp(at: currentMouse) }
        return snapshot.keys.compactMap { combo -> HeldInput? in
            guard let code = KeyCodes.keyCode(for: combo.key) else { return nil }
            return .key(code: code, flagsRaw: KeyCodes.flags(for: combo).rawValue)
        } + snapshot.buttons.map { .leftMouse(button: $0) }
    }
}

// MARK: - Settings

/// Whether Skyfall may act, and where, persisted in UserDefaults. The default
/// is to ask; the explanation sheet for "all apps" is shown once.
public struct LiveSettings {
    public static let policyKey = "skyfall.actingPolicy"
    public static let allowedAppsKey = "skyfall.allowedApps"
    public static let blockedAppsKey = "skyfall.blockedApps"
    /// Up to 0.2.3: the on/off switch the policy replaced.
    public static let liveModeKey = "skyfall.liveMode"
    public static let explanationSeenKey = "skyfall.liveExplanationSeen"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Whoever had live mode on keeps acting everywhere; everyone else is
    /// asked.
    public var policy: ActingPolicy {
        get {
            if let policy = defaults.string(forKey: Self.policyKey).flatMap(ActingPolicy.init) {
                return policy
            }
            return defaults.bool(forKey: Self.liveModeKey) ? .always : .ask
        }
        nonmutating set {
            defaults.set(newValue.rawValue, forKey: Self.policyKey)
            // An older version opened later must not act on a stale switch.
            defaults.set(newValue.actsEverywhere, forKey: Self.liveModeKey)
        }
    }

    /// The apps allowed for good: bundle identifier to name.
    public var allowedApps: [String: String] {
        defaults.dictionary(forKey: Self.allowedAppsKey) as? [String: String] ?? [:]
    }

    public func allowApp(bundleId: String, name: String) {
        var apps = allowedApps
        apps[bundleId] = name
        defaults.set(apps, forKey: Self.allowedAppsKey)
    }

    public func removeAllowedApp(bundleId: String) {
        var apps = allowedApps
        apps[bundleId] = nil
        defaults.set(apps, forKey: Self.allowedAppsKey)
    }

    /// The apps Skyfall never acts in, whatever the policy: bundle identifier
    /// to name.
    public var blockedApps: [String: String] {
        defaults.dictionary(forKey: Self.blockedAppsKey) as? [String: String] ?? [:]
    }

    public func blockApp(bundleId: String, name: String) {
        var apps = blockedApps
        apps[bundleId] = name
        defaults.set(apps, forKey: Self.blockedAppsKey)
        // Unblocked later, it asks again.
        removeAllowedApp(bundleId: bundleId)
    }

    public func unblockApp(bundleId: String) {
        var apps = blockedApps
        apps[bundleId] = nil
        defaults.set(apps, forKey: Self.blockedAppsKey)
    }

    /// An app whose identifier cannot be read is recognized by its name.
    public func isBlocked(bundleId: String?, name: String) -> Bool {
        let apps = blockedApps
        guard let bundleId else {
            return apps.values.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
        }
        return apps.keys.contains { $0.caseInsensitiveCompare(bundleId) == .orderedSame }
    }

    /// Settings that only ever show, kept apart from the user's own
    /// (benchmarks and checks, which must never act).
    public static func showOnly() -> LiveSettings {
        let suite = NSTemporaryDirectory() + "skyfall.show-only.\(ProcessInfo.processInfo.processIdentifier)"
        let settings = LiveSettings(defaults: UserDefaults(suiteName: suite)!)
        settings.policy = .showOnly
        return settings
    }

    public var explanationSeen: Bool {
        get { defaults.bool(forKey: Self.explanationSeenKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.explanationSeenKey) }
    }
}
