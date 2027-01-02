#if DEBUG
import AppKit
import Testing
import ClockSupport
@testable import TandemApp
@testable import TandemInput
import TandemLive
import TandemSession

@MainActor private final class InputProbe: EventPoster, SessionLog {
    func post(_ event: OSEvent) throws { Issue.record("Unexpected desktop input") }
    func safe(_ text: String) -> String { text }
    func write(_ direction: String, _ event: Object) {}
}

// Exercise the actual Quartz callbacks with an in-memory event. There is
// no event tap registration or posting. The proxy argument is never used.
@MainActor @Test(arguments:["watch","press","held","recheck","own","unhandled","takeover",
    "typing","pointer","click","flags","drag","scroll","release","timeout","disabled","noPanel"])
func eventTapRouting(_ route: String) throws {
    let tap = UserInputTap(), executor = TandemInput.Executor(testSink:InputProbe())
    tap.executor = executor
    var observed = [ObservedInput]()
    if route != "noPanel" {
        executor.panelInput = { input in
            observed.append(input)
            return route != "unhandled" && route != "takeover"
        }
    }
    let mask = CGEventMask(1) << CGEventType.keyDown.rawValue | CGEventMask(1) << CGEventType.keyUp.rawValue
    #expect(UserInputTap.observation == .listenOnly)
    #expect(UserInputTap.reviewMask == mask)
    #expect(!executor.needsEscapeTap)
    executor.awaitingDecision = true
    if route != "watch" { executor.reviewingAction = true }
    if route == "recheck" { executor.reviewingAction = false }
    #expect(executor.needsEscapeTap == (route != "watch" && route != "noPanel"))
    let context = Unmanaged.passUnretained(tap).toOpaque()
    let proxy = OpaquePointer(context)
    let key = route == "typing" || route == "takeover" ? Keys.codes["a"]! : Keys.escapeKeyCode
    let event = try #require(CGEvent(keyboardEventSource:nil,virtualKey:key,keyDown:true))
    var tick: UInt64 = 1_000_000_000
    func deliver(_ type: CGEventType, repeatKey: Bool = false) -> Bool {
        tick += 1_000_000
        event.timestamp = tick
        event.setIntegerValueField(.keyboardEventAutorepeat,value:repeatKey ? 1 : 0)
        if executor.needsEscapeTap && (type == .keyUp || type == .keyDown || type == .tapDisabledByTimeout) {
            if reviewCallback(proxy,type,event,context) == nil { return true }
        }
        let result = inputCallback(proxy,type,event,context)
        #expect(result?.takeUnretainedValue() === event)
        return false
    }
    let type: CGEventType = switch route {
    case "timeout": .tapDisabledByTimeout
    case "disabled": .tapDisabledByUserInput
    case "pointer": .mouseMoved
    case "click": .leftMouseDown
    case "flags": .flagsChanged
    case "drag": .otherMouseDragged
    case "scroll": .scrollWheel
    case "release": .keyUp
    default: .keyDown
    }
    #expect(event.getIntegerValueField(.keyboardEventKeycode) == Int64(key))
    if route == "own" { event.setIntegerValueField(.eventSourceUserData,value:InputTag.value) }
    let belongs = ["press","held","recheck"].contains(route)
    let disabled = route == "disabled" || route == "timeout"
    #expect(deliver(type) == belongs)
    #expect(executor.reviewEscapePressed == belongs)
    #expect((executor.stopReason != nil) == disabled)
    #expect(observed.count == (disabled || route == "own" || route == "noPanel" ? 0 : 1))
    #expect((executor.generation > 0) == ["takeover","unhandled","noPanel"].contains(route))
    if disabled { #expect(throws:InputFailure.interrupted) { try executor.check(0) } }
    executor.reviewingAction = false
    executor.awaitingDecision = false
    #expect(executor.needsEscapeTap == belongs)
    if route == "held" { #expect(deliver(.keyDown,repeatKey:true)) }
    if belongs {
        #expect(deliver(.keyUp))
        #expect(!executor.needsEscapeTap)
        #expect(!deliver(.keyUp))
        executor.awaitingDecision = true
        #expect(!executor.reviewEscapePressed)
    }
    withExtendedLifetime(tap) {}
}

// Closing a review turns off its key filter, and macOS reports that to the filter's own callback.
@MainActor @Test(arguments:["closed","timeout","general"])
func closingAReviewIsNotALostMonitor(_ route: String) throws {
    let tap = UserInputTap(), executor = TandemInput.Executor(testSink:InputProbe())
    tap.executor = executor
    executor.panelInput = { _ in true }
    executor.awaitingDecision = true
    executor.reviewingAction = true
    executor.reviewingAction = false
    executor.awaitingDecision = false
    #expect(!executor.needsEscapeTap)
    let context = Unmanaged.passUnretained(tap).toOpaque(), proxy = OpaquePointer(context)
    let event = try #require(CGEvent(keyboardEventSource:nil,virtualKey:Keys.escapeKeyCode,keyDown:true))
    let ticket = executor.generation
    switch route {
    case "closed": _ = reviewCallback(proxy,.tapDisabledByUserInput,event,context)
    case "timeout": _ = reviewCallback(proxy,.tapDisabledByTimeout,event,context)
    default: _ = inputCallback(proxy,.tapDisabledByUserInput,event,context)
    }
    #expect((executor.stopReason == nil) == (route == "closed"))
    if route == "closed" { try executor.check(ticket) }
    withExtendedLifetime(tap) {}
}

@MainActor @Test func onlyADeliberatelyClosedFilterIsForgiven() {
    for type in [CGEventType.tapDisabledByTimeout,.tapDisabledByUserInput] {
        for filter in [true,false] { for reviewing in [true,false] { for on in [true,false] {
            let forgiven = type == .tapDisabledByUserInput && filter && (!reviewing || on)
            #expect(UserInputTap.lost(type,filter:filter,reviewing:reviewing,filterOn:on) == !forgiven)
        } } }
    }
}

@MainActor @Test(arguments:[true,false])
func eventManualEscapeAfterYes(_ escape:Bool) async throws {
    _ = NSApplication.shared
    let probe = InputProbe(), app = Controller(clock:ManualClock())
    let executor = TandemInput.Executor(testSink:probe)
    let loop = Loop(executor:executor,log:probe)
    app.renderOffscreen = true
    app.attach(loop,executor:executor,voice:false)
    loop.onReady?()
    executor.awaitingDecision = true
    executor.reviewingAction = true
    let review = Task { await app.confirm("Delete the selected document?") }
    defer {
        review.cancel()
        executor.reviewingAction = false
        executor.awaitingDecision = false
        loop.stop()
        app.detach()
    }
    for _ in 0..<20_000 where !app.decision.pending { await Task.yield() }
    try #require(app.decision.pending)
    app.decision.resolve(true,source:.button)
    if escape {
        #expect(executor.consumeReviewEscape(.init(kind:.keyDown,keyCode:Keys.escapeKeyCode,time:2)))
        #expect(executor.consumeReviewEscape(.init(kind:.keyUp,keyCode:Keys.escapeKeyCode,time:2.1)))
    }
    #expect(await review.value == !escape)
    #expect(loop.reviewSource == (escape ? "escape" : "button"))
}
#endif
