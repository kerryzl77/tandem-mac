import AppKit
import Carbon
import Security
import TandemLive
import TandemInput
import TandemCore

enum Phase: String, CaseIterable {
    case idle = "Idle", listening = "Listening", thinking = "Thinking", acting = "Acting"
    case waiting = "Waiting for you", error = "Error"
    var icon: String {
        switch self {
        case .idle: "circle.lefthalf.filled.inverse"
        case .listening: "waveform"
        case .thinking: "ellipsis"
        case .acting: "cursorarrow.click.2"
        case .waiting: "hand.raised.fill"
        case .error: "exclamationmark.triangle.fill"
        }
    }
    var color: NSColor {
        switch self {
        case .idle: .tandem
        case .listening: .init(rgb:0x00786F)
        case .thinking: .init(rgb:0x7042B8)
        case .acting: .init(rgb:0x1B62CC)
        case .waiting: .init(rgb:0xA75908)
        case .error: .init(rgb:0xB53048)
        }
    }
}

struct SessionState {
    enum Event { case open, ready, request, action, confirm, yes, no, deny, pause, resume, stop, fail
               case note }   // Shows a message. Changes nothing else.
    private(set) var phase = Phase.idle
    private(set) var paused = false
    private(set) var active = false
    mutating func apply(_ event: Event) {
        switch event {
        case .open: active = true; paused = false; phase = .thinking
        case .ready where active: phase = .listening
        case .request where active: phase = .thinking
        case .action where active: phase = .acting
        case .confirm where active: phase = .waiting
        case .yes where active && phase == .waiting: phase = .acting
        // A declined action ends the review. The session and request go on.
        case .deny where active && phase == .waiting: phase = .thinking
        case .pause where active: active = false; paused = true; phase = .waiting
        case .resume where paused: active = true; paused = false; phase = .listening
        case .no, .stop: self = SessionState()
        case .fail: active = false; paused = false; phase = .error
        default: break
        }
    }
}

@MainActor final class ReviewAudio {
    private var lastSample: ContinuousClock.Instant?
    private(set) var interrupted = false

    func observe(_ level: Double, started: ContinuousClock.Instant, decision: Decision) {
        lastSample = started
        if level >= 0.035 {
            interrupted = true
            decision.resolve(false,source:.voice)
        }
    }

    func quiet(at now: ContinuousClock.Instant) -> Bool {
        !interrupted && lastSample.map { now - $0 < .milliseconds(300) } == true
    }

    // Keep the same decision open through the next microphone reading. A quiet
    // reading requested before zero cannot cover speech at the end of the countdown.
    func quietThroughDeadline(clock: any SessionClock) async -> Bool {
        let end = clock.now
        guard quiet(at:end) else { return false }
        while !interrupted && !Task.isCancelled && clock.now - end < .milliseconds(200) {
            if let lastSample, lastSample >= end { return true }
            do { try await clock.sleep(until:clock.now + .milliseconds(10)) } catch { return false }
        }
        return false
    }
}

@MainActor final class Decision {
    private let clock: any SessionClock
    init(clock: any SessionClock = SystemSessionClock()) { self.clock = clock }
    private var continuation: CheckedContinuation<Bool,Never>?
    private var timer: Task<Void,Never>?
    var pending: Bool { continuation != nil }

    static let seconds = 5
    static let explicitSeconds = 15
    static let explicitHint = "Yes or No  ·  Expires in \(explicitSeconds)s"
    enum Source: String { case countdown, tab, button, typed, voice, escape, timeout, interrupted }
    private(set) var source: Source = .interrupted
    private(set) var expired = false
    private var timed = false
    private var generation = 0
    func ask(timeout: Duration = .seconds(Decision.explicitSeconds), seconds: Int = Decision.seconds,
             countdown: (@MainActor (Int) async -> Bool)? = nil,
             fallback: (() -> Void)? = nil,
             visible: (@MainActor () -> Bool)? = nil) async -> Bool {
        guard !pending, !Task.isCancelled else { return false }
        expired = false
        timed = countdown != nil
        source = .interrupted
        generation += 1
        let own = generation
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                let started = clock.now
                timer = Task { [weak self,clock] in
                    var deadline = started + timeout
                    if let countdown {
                        // AppKit can deliver the initial occlusion notification
                        // after orderFront returns. Keep cancellation live and
                        // start the entire interval only when actually visible.
                        if let visible {
                            while !visible() {
                                guard clock.now - started < .milliseconds(250) else {
                                    if self?.generation == own { self?.resolve(false) }
                                    return
                                }
                                do { try await clock.sleep(until:clock.now + .milliseconds(16)) } catch { return }
                                guard !Task.isCancelled, self?.generation == own, self?.pending == true else { return }
                            }
                        }
                        deadline = (visible == nil ? started : clock.now) + .seconds(seconds)
                        for remaining in (0..<seconds).reversed() {
                            let due = deadline - .seconds(remaining)
                            do { try await clock.sleep(until:due) } catch { return }
                            guard !Task.isCancelled, self?.generation == own else { return }
                            // A blocked UI, sleep or hidden review cannot give permission.
                            let ready = clock.now - due < .milliseconds(500) ? await countdown(remaining) : false
                            // No, Esc, voice or Tab can resolve this decision during the final sample.
                            guard !Task.isCancelled, self?.generation == own, self?.pending == true else { return }
                            guard ready, clock.now - due < .milliseconds(500) else {
                                if let fallback {
                                    self?.timed = false
                                    fallback()
                                    do { try await clock.sleep(until:clock.now + timeout) } catch { return }
                                    guard !Task.isCancelled, self?.generation == own else { return }
                                    self?.expired = true
                                }
                                self?.resolve(false)
                                return
                            }
                        }
                        self?.resolve(true,source:.countdown)
                    } else {
                        do { try await clock.sleep(until:deadline) } catch { return }
                        guard !Task.isCancelled, self?.generation == own else { return }
                        self?.expired = true
                        self?.resolve(false)
                    }
                }
            }
        } onCancel: { Task { @MainActor in if self.generation == own { self.resolve(false) } } }
    }

    func resolve(_ value: Bool, source: Source = .interrupted) {
        guard pending else { return }
        // Only the countdown and guarded Tab path verify visibility and audio.
        // A stray Yes must also disarm the timer before it can send.
        let valid = timed ? source == .countdown || source == .tab : source == .typed || source == .button
        self.source = expired ? .timeout : (value && !valid ? .interrupted : source)
        timer?.cancel()
        let c = continuation
        continuation = nil
        c?.resume(returning:value && valid && !expired)
    }

    func respond(_ answer: String) {
        resolve(answer.trimmingCharacters(in:.whitespacesAndNewlines).lowercased() == "yes",source:.typed)
    }
}

struct Vault {
    var service = "dev.tandem.app"
    var isolated: SecKeychain?
    struct Status: Error, CustomStringConvertible {
        let code: OSStatus
        var description: String { "Keychain error (OSStatus \(code))" }
    }
    private var query: [String:Any] {
        var q: [String:Any] = [kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:service,
         kSecAttrAccount as String:"api-key"]
        if let isolated { q[kSecMatchSearchList as String] = [isolated] }
        return q
    }
    private func check(_ status: OSStatus) throws {
        if status != errSecSuccess { throw Status(code:status) }
    }
    // Startup checks only for an item. Never ask to unlock the keychain here.
    func containsKey() -> Bool {
        var q = query
        q[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }
    func read() throws -> String? {
        var q = query, value: CFTypeRef?
        q[kSecReturnData as String] = true
        let status = SecItemCopyMatching(q as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = value as? Data else { throw SessionIssue.credential }
        return String(data:data,encoding:.utf8)
    }
    func save(_ text: String) throws {
        guard !text.isEmpty else { throw Failure("Paste an API key first.") }
        let change = [kSecValueData as String:Data(text.utf8)]
        var q = query
        if let isolated {
            q.removeValue(forKey:kSecMatchSearchList as String)
            q[kSecUseKeychain as String] = isolated
        }
        q[kSecValueData as String] = Data(text.utf8)
        let status = SecItemAdd(q as CFDictionary,nil)
        if status == errSecDuplicateItem {
            try check(SecItemUpdate(query as CFDictionary,change as CFDictionary))
        } else { try check(status) }
    }
    func remove() throws { try check(SecItemDelete(query as CFDictionary)) }
}

/// One instance per running app, shared across successive model sessions.
@MainActor final class AppCredentials {
    private var temporary: String?
    private let contains: () -> Bool
    private let read: () throws -> String?
    private let write: (String) throws -> Void

    init(contains: @escaping () -> Bool = Vault().containsKey,
         read: @escaping () throws -> String? = Vault().read,
         write: @escaping (String) throws -> Void = Vault().save) {
        self.contains = contains
        self.read = read
        self.write = write
    }
    var usingTemporary: Bool { temporary != nil }
    var available: Bool { usingTemporary || contains() }
    func current() throws -> String? { try temporary ?? read() }
    func useUntilQuit(_ value: String) { temporary = value }
    func forget() { temporary = nil }
    func persist(_ value: String) throws {
        try write(value)
        forget()
    }
}

enum Shortcut: Int, CaseIterable {
    case control, optionControl, controlShift
    func matches(_ event: ObservedInput) -> Bool {
        let mask = Keys.flags(for:["cmd","shift","control","option"])
        let modifiers = [[],["option"],["shift"]][rawValue] + ["control"]
        return event.keyCode == UInt16(kVK_Space) && event.flags & mask == Keys.flags(for:modifiers)
    }
    var title: String { ["⌃ Space","⌃⌥ Space","⌃⇧ Space"][rawValue] }
    var flags: UInt32 { UInt32(controlKey | [0,optionKey,shiftKey][rawValue]) }
}

@MainActor final class HotKey {
    private var reference: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var stopReference: EventHotKeyRef?
    private var sendReference: EventHotKeyRef?
    private var sendID: UInt32 = 0x80000000
    private var sendEarly: (() -> Void)?
    var tabActive: Bool { sendReference != nil }
    @discardableResult func reviewTab(_ send: (() -> Void)?) -> Bool {
        if let sendReference { UnregisterEventHotKey(sendReference) }
        sendReference = nil
        sendEarly = nil
        guard let send else { return true }
        sendID &+= 1
        let id = EventHotKeyID(signature:0x544E444D,id:sendID)
        guard handler != nil, RegisterEventHotKey(UInt32(kVK_Tab),0,id,
                GetApplicationEventTarget(),0,&sendReference) == noErr else { return false }
        sendEarly = send
        return true
    }
    private(set) var stopID: UInt32 = 100
    var stop: () -> Void = {}
    var fire: () -> Void = {}
    init() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),eventKind:UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _,event,ptr in
            guard let ptr, let event else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size,nil,&key)
            guard key.signature == 0x544E444D else { return OSStatus(eventNotHandledErr) }
            return MainActor.assumeIsolated {
                let hotKey = Unmanaged<HotKey>.fromOpaque(ptr).takeUnretainedValue()
                return hotKey.dispatch(key.id) ? noErr : OSStatus(eventNotHandledErr)
            }
        },1,&type,Unmanaged.passUnretained(self).toOpaque(),&handler)
    }
    // Use separate IDs so Stop can never start another session. Ignore a
    // delayed press from an older session even if a new one has already begun.
    func dispatch(_ id: UInt32) -> Bool {
        if tabActive && id == sendID { sendEarly?(); return true }
        if stopReference != nil && id == stopID { stop(); return true }
        if reference != nil && (1...UInt32(Shortcut.allCases.count)).contains(id) { fire(); return true }
        return false
    }

    @discardableResult func enableStop(_ enabled: Bool) -> Bool {
        if !enabled {
            if let stopReference { UnregisterEventHotKey(stopReference) }
            stopReference = nil
            return true
        }
        guard stopReference == nil else { return true }
        stopID &+= 1
        let id = EventHotKeyID(signature:0x544E444D,id:stopID)
        // If another app owns the chord the Quartz and panel routes still work.
        return handler != nil && RegisterEventHotKey(UInt32(kVK_ANSI_Period),UInt32(cmdKey | shiftKey),
            id,GetApplicationEventTarget(),0,&stopReference) == noErr
    }

    @discardableResult func register(_ key: Shortcut) -> Bool {
        var handle: EventHotKeyRef?
        let id = EventHotKeyID(signature:0x544E444D,id:UInt32(key.rawValue+1))
        guard handler != nil, RegisterEventHotKey(UInt32(kVK_Space),key.flags,id,
            GetApplicationEventTarget(),0,&handle) == noErr else { return false }
        if let reference { UnregisterEventHotKey(reference) }
        reference = handle
        return true
    }
    isolated deinit {
        if let reference { UnregisterEventHotKey(reference) }
        if let stopReference { UnregisterEventHotKey(stopReference) }
        if let sendReference { UnregisterEventHotKey(sendReference) }
        if let handler { RemoveEventHandler(handler) }
    }
}
