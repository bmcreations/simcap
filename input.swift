// Input mode: `simcap <udid> -input` injects touches, buttons and keys through
// SimulatorKit's Indigo HID client and captures nothing. The server runs one
// per simulator, separate from the video process, so /api/input works with no
// session open and a video relaunch never takes input down with it.
//
// stdin is one command per line, and every command gets exactly one line back
// on stdout, `ok` or `err <why>`, so the caller sees a failure instead of
// assuming its tap landed. Coordinates are framebuffer pixels, which is also
// what the video stream carries: simcap does not downscale.
//
//   touch down|move|up X Y
//   tap X Y
//   swipe X0 Y0 X1 Y1 MS
//   touch2 down|move|up X0 Y0 X1 Y1   two fingers, CoreDevice only
//   pinch X Y FROM TO MS       two fingers either side of X,Y on a level
//                              line, FROM px apart moving to TO px apart
//   button home|lock|appSwitcher|playPause|crownUp|crownDown
//   key USAGE [shift]          press and release one HID keyboard usage
//   keydown USAGE | keyup USAGE
//   size                       -> ok W H
//   ui                         -> ok {json}, the accessibility tree (ax.swift)
//   shot BASE64-PATH           -> ok          (capture live IOSurface as PNG to path)
//   orient get|set NAME|rotate left|right   -> ok NAME locked|unlocked
//                              (orientation.swift)
//   hwkeyboard on|off          connect or disconnect the hardware keyboard,
//                              which hides or restores the on-screen one
//
// Measured on an iPhone 17 simulator, iOS 27.0, Xcode 27.0: every message
// completed in 1-3ms. The builders are private and moved in iOS 26 -- the
// five-argument mouse call idb and AXe use stopped working there -- so each
// signature below is the one that was run, not one inferred from a header.

import CoreGraphics
import Foundation
import ObjectiveC

private let anyImage = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT

private func sym<T>(_ name: String, _: T.Type) -> T {
    guard let p = dlsym(anyImage, name) else { fail("SimulatorKit has no \(name)") }
    return unsafeBitCast(p, to: T.self)
}

// The phone's digitizer and its button target. A message aimed at a target
// nothing registered takes backboardd down.
private let touchTarget: UInt32 = 0x32
private let buttonTarget: UInt32 = 0x33

private typealias MouseFn = @convention(c) (UnsafePointer<CGPoint>, UnsafePointer<CGPoint>?, UInt32, UInt32, UInt32,
                                            Double, Double, Double, Double) -> UnsafeMutableRawPointer?
private typealias ButtonFn = @convention(c) (UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?
private typealias ArbitraryFn = @convention(c) (UInt32, UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?

private final class HID {
    let client: AnyObject
    let cls: AnyClass
    let sendSel = NSSelectorFromString("sendWithMessage:freeWhenDone:completionQueue:completion:")
    let completions = DispatchQueue(label: "simcap.hid.completions")
    let mouse = sym("IndigoHIDMessageForMouseNSEvent", MouseFn.self)
    let button = sym("IndigoHIDMessageForButton", ButtonFn.self)
    let arbitrary = sym("IndigoHIDMessageForHIDArbitrary", ArbitraryFn.self)

    init(device: NSObject) {
        guard let cls = NSClassFromString("_TtC12SimulatorKit24SimDeviceLegacyHIDClient") else {
            fail("SimulatorKit has no SimDeviceLegacyHIDClient")
        }
        self.cls = cls
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        typealias InitFn = @convention(c) (AnyObject, Selector, AnyObject, AutoreleasingUnsafeMutablePointer<NSError?>) -> Unmanaged<AnyObject>?
        let allocSel = NSSelectorFromString("alloc"), initSel = NSSelectorFromString("initWithDevice:error:")
        // init consumes its receiver, so alloc's +1 goes straight to it.
        // Taking it as retained here would release it a second time when this
        // scope ends, and the client would be freed before its first send.
        let raw = unsafeBitCast(class_getMethodImplementation(object_getClass(cls), allocSel)!, to: AllocFn.self)(cls, allocSel)!
            .takeUnretainedValue()
        var err: NSError?
        guard let client = withUnsafeMutablePointer(to: &err, {
            unsafeBitCast(class_getMethodImplementation(cls, initSel)!, to: InitFn.self)(raw, initSel, device, AutoreleasingUnsafeMutablePointer($0))?
                .takeRetainedValue()
        }) else { fail("HID client: \(err?.localizedDescription ?? "init returned nil")") }
        self.client = client
    }

    // send hands the message over, freeing it when done, and waits for the
    // completion so a reply of `ok` means the simulator took it.
    func send(_ msg: UnsafeMutableRawPointer?) throws {
        guard let msg else { throw InputError("message builder returned nil") }
        typealias Fn = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer, ObjCBool, AnyObject?, AnyObject?) -> Void
        let done = DispatchSemaphore(value: 0)
        var sendErr: Error?
        let completion: @convention(block) (NSError?) -> Void = { e in sendErr = e; done.signal() }
        unsafeBitCast(class_getMethodImplementation(cls, sendSel)!, to: Fn.self)(client, sendSel, msg, true, completions, completion as AnyObject)
        if done.wait(timeout: .now() + 2) == .timedOut { throw InputError("no completion in 2s") }
        if let sendErr { throw InputError("send: \(sendErr.localizedDescription)") }
    }



    // The nine-argument mouse call, with the point normalised to the screen.
    // Of the two recipes tried it missed nothing in 10 open-and-close taps,
    // where the IOHIDEvent digitizer wrapper missed 3 of 16.
    func touch(_ phase: TouchPhase, _ nx: Double, _ ny: Double, _ w: Double, _ h: Double) throws {
        var p = CGPoint(x: nx, y: ny)
        let (event, direction): (UInt32, UInt32) = switch phase {
        case .down: (1, 1)
        case .up: (2, 2)
        case .move: (6, 0)
        }
        try send(withUnsafePointer(to: &p) { mouse($0, nil, touchTarget, event, direction, 1, 1, w, h) })
    }

    // Home is 0 and lock is 1; direction 1 is down and 2 is up.
    func press(_ code: UInt32) throws {
        try send(button(code, 1, buttonTarget))
        usleep(100_000)
        try send(button(code, 2, buttonTarget))
    }

    // SimulatorKit delivers the Digital Crown separately from the keyboard
    // and digitizer, including when CoreDevice owns those two devices.
    func turnCrown(down: Bool) throws {
        typealias CrownFn = @convention(c) (Double) -> UnsafeMutableRawPointer?
        guard let symbol = dlsym(anyImage, "IndigoHIDMessageForDigitalCrownEvent") else {
            throw InputError("SimulatorKit has no Digital Crown support")
        }
        let crown = unsafeBitCast(symbol, to: CrownFn.self)
        // Send a short turn over several ticks. The app determines the distance.
        for _ in 0..<4 {
            try send(crown(down ? 50 : -50))
            usleep(32_000)
        }
    }

    func playPause() throws {
        // Consumer page, Play/Pause. The keyboard space bar is text in a field.
        try send(arbitrary(touchTarget, 0x0c, 0xcd, 1))
        usleep(80_000)
        try send(arbitrary(touchTarget, 0x0c, 0xcd, 2))
    }

    // Page 7 is the HID keyboard page; operation 1 is down and 2 is up.
    func key(_ usage: UInt32, down: Bool) throws {
        try send(arbitrary(touchTarget, 7, usage, down ? 1 : 2))
    }
}

enum TouchPhase { case down, move, up }

struct InputError: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}

let leftShift: UInt32 = 225

// setHardwareKeyboard is Simulator.app's "Connect Hardware Keyboard". With it
// on, iOS stops raising its own keyboard for a focused field and takes typing
// from HID keys, which is what a viewer typing on its phone sends. The method
// is on SimDevice and reports its encoding as B32@0:8B16C20^@24: a BOOL, an
// unsigned char keyboard type, and an NSError**. Type 0 is the one that was
// run. CoreSimulator has no getter, and the simulator's own
// HardwareKeyboardLastSeen stays 1 after it is turned off, so nothing reads
// the state back.
private func setHardwareKeyboard(_ device: NSObject, _ on: Bool) throws {
    let sel = NSSelectorFromString("setHardwareKeyboardEnabled:keyboardType:error:")
    guard let imp = class_getMethodImplementation(type(of: device), sel), device.responds(to: sel) else {
        throw InputError("SimDevice has no setHardwareKeyboardEnabled:keyboardType:error:")
    }
    typealias Fn = @convention(c) (AnyObject, Selector, ObjCBool, UInt8, AutoreleasingUnsafeMutablePointer<NSError?>) -> ObjCBool
    var err: NSError?
    let ok = withUnsafeMutablePointer(to: &err) {
        unsafeBitCast(imp, to: Fn.self)(device, sel, ObjCBool(on), 0, AutoreleasingUnsafeMutablePointer($0))
    }
    if !ok.boolValue { throw InputError("hwkeyboard: \(err?.localizedDescription ?? "refused")") }
}

// screen is the streamed framebuffer's width and height, its clockwise turn
// to upright, and its panel's screenID, which a touch is aimed at (0 for the
// main screen). Coordinates arrive on the upright screen, the space the
// video, simctl's screenshot and the accessibility tree share.
func runInput(device: NSObject, udid: String, screen: @escaping () -> (Int, Int, Int, UInt32), screenshot: @escaping (String) throws -> Void) -> Never {
    // Everything that builds a message runs on the main thread: the mouse
    // builder reads AppKit's per-thread state, and off the main thread the
    // simulator drops what it builds without a word.
    let hid = HID(device: device)
    log("input ready")

    // norm maps an upright point to one normalised to the framebuffer, and
    // returns the framebuffer's size and panel beside it. The panel is the
    // one capture would stream now (chooseSurface), probed at the touch, so
    // through a fold a touch follows the picture rather than CoreDevice's
    // lit panel, which names the new one up to 200ms later.
    func norm(_ x: Double, _ y: Double) throws -> (Double, Double, Double, Double, UInt32) {
        let (w, h, t, id) = screen()
        guard w > 0, h > 0 else { throw InputError("no framebuffer") }
        let (uw, uh) = turned(w, h, t)
        let (px, py) = panelNorm(min(max(x / Double(uw), 0), 1), min(max(y / Double(uh), 0), 1), t)
        return (px, py, Double(w), Double(h), id)
    }

    // aheadOfLit logs a touch-down aimed at a panel CoreDevice does not yet
    // name, the case this choice exists for.
    func aheadOfLit(_ id: UInt32) {
        guard panelCount() >= 2, let lit = litDisplay()?.id, lit != id else { return }
        log("input: touch on panel \(id) while CoreDevice names \(lit)")
    }

    // Touch, tap and swipe, the same through either client.
    func gesture(_ f: [Substring], _ touch: (TouchPhase, Double, Double, Double, Double, UInt32) throws -> Void) throws -> Bool {
        func num(_ i: Int) throws -> Double {
            guard i < f.count, let v = Double(f[i]) else { throw InputError("\(f[0]): argument \(i) is not a number") }
            return v
        }
        switch f[0] {
        case "touch":
            guard f.count == 4 else { throw InputError("touch down|move|up X Y") }
            let phase: TouchPhase
            switch f[1] {
            case "down": phase = .down
            case "move": phase = .move
            case "up": phase = .up
            default: throw InputError("touch phase \(f[1])")
            }
            let (x, y, w, h, id) = try norm(try num(2), try num(3))
            if phase == .down { aheadOfLit(id) }
            try touch(phase, x, y, w, h, id)
        case "tap":
            let (x, y, w, h, id) = try norm(try num(1), try num(2))
            aheadOfLit(id)
            try touch(.down, x, y, w, h, id)
            usleep(60_000)
            try touch(.up, x, y, w, h, id)
        case "swipe":
            // One panel for the whole swipe, the one under its start.
            let (x0, y0, w, h, id) = try norm(try num(1), try num(2))
            let (x1, y1, _, _, _) = try norm(try num(3), try num(4))
            aheadOfLit(id)
            let ms = max(try num(5), 16)
            let steps = max(Int(ms / 16), 1)
            try touch(.down, x0, y0, w, h, id)
            for i in 1...steps {
                usleep(useconds_t(ms * 1000 / Double(steps)))
                let t = Double(i) / Double(steps)
                try touch(.move, x0 + (x1 - x0) * t, y0 + (y1 - y0) * t, w, h, id)
            }
            try touch(.up, x1, y1, w, h, id)
        default:
            return false
        }
        return true
    }

    func handle(_ f: [Substring]) throws -> String {
        func num(_ i: Int) throws -> Double {
            guard i < f.count, let v = Double(f[i]) else { throw InputError("\(f[0]): argument \(i) is not a number") }
            return v
        }
        // The legacy client has one digitizer target and ignores the panel.
        if try gesture(f, { p, x, y, w, h, _ in try hid.touch(p, x, y, w, h) }) { return "ok" }
        switch f[0] {
        case "size":
            let (w, h, t, _) = screen()
            let (uw, uh) = turned(w, h, t)
            return "ok \(uw) \(uh)"
        case "display":
            // The lit panel's screen ID, for simctl's --display, or 0 when
            // CoreDevice has not said which panel is lit.
            return "ok \(litDisplay()?.id ?? 0)"
        case "panels":
            return "ok \(panelCount())"
        case "posture":
            return "ok \(posture())"
        case "button":
            guard f.count == 2 else { throw InputError("button NAME") }
            switch f[1] {
            case "home": try hid.press(0)
            case "lock": try hid.press(1)
            case "playPause": try hid.playPause()
            // Two Home presses 150ms apart, as a finger does it. The switcher
            // was shown on the first try this way.
            case "appSwitcher":
                try hid.press(0)
                usleep(150_000)
                try hid.press(0)
            default: throw InputError("unknown button \(f[1])")
            }
        case "key":
            let usage = UInt32(try num(1))
            let shift = f.count > 2 && f[2] == "shift"
            if shift { try hid.key(leftShift, down: true) }
            try hid.key(usage, down: true)
            usleep(30_000)
            try hid.key(usage, down: false)
            if shift { try hid.key(leftShift, down: false) }
        case "keydown", "keyup":
            try hid.key(UInt32(try num(1)), down: f[0] == "keydown")
        default:
            throw InputError("unknown command \(f[0])")
        }
        return "ok"
    }

    var tree: AXTree?
    func ui() throws -> String {
        if tree == nil { tree = try AXTree(device: device) }
        let data = try JSONSerialization.data(withJSONObject: try tree!.dump(), options: [.sortedKeys])
        return "ok " + String(decoding: data, as: UTF8.self)
    }

    func front() throws -> String {
        if tree == nil { tree = try AXTree(device: device) }
        return "ok \(try tree!.frontPid())"
    }

    // Buttons and keys go through CoreDevice when it opens, and through the
    // legacy client otherwise; see hub.swift for why it is all or nothing.
    // It is opened on the first button or key, on this reader thread,
    // because opening blocks and the main thread sends touches.
    var hub: Result<HubHID, InputError>?
    func route() -> HubHID? {
        if hub == nil {
            hub = HubHID.open(udid: udid)
            switch hub! {
            case .success: log("buttons and keys through CoreDevice")
            case .failure(let e): log("buttons and keys through the legacy client: \(e)")
            }
        }
        if case .success(let h) = hub! { return h }
        return nil
    }

    // A hinge on the legacy route opens the vendor capability by itself,
    // and keeps trying on later hinges until it does.
    var hingeOnly: HubHinge?
    func hingeLegacy(_ f: [Substring]) -> String {
        guard f.count == 2, let deg = Double(f[1]) else { return "err hinge DEGREES" }
        if hingeOnly == nil {
            switch openHinge(udid: udid) {
            case .success(let v): hingeOnly = v
            case .failure(let e): return "err hinge needs CoreDevice, which did not open: \(e)"
            }
        }
        do { try hingeOnly!.set(deg); pollLitFast(); return "ok" } catch { return "err \(error)" }
    }

    // Two-finger gestures exist only on the CoreDevice route: the legacy
    // client's mouse builder takes one point.
    func twoFinger(_ f: [Substring], _ h: HubHID) throws -> Bool {
        func num(_ i: Int) throws -> Double {
            guard i < f.count, let v = Double(f[i]) else { throw InputError("\(f[0]): argument \(i) is not a number") }
            return v
        }
        switch f[0] {
        case "touch2":
            guard f.count == 6 else { throw InputError("touch2 down|move|up X0 Y0 X1 Y1") }
            let phase: TouchPhase
            switch f[1] {
            case "down": phase = .down
            case "move": phase = .move
            case "up": phase = .up
            default: throw InputError("touch2 phase \(f[1])")
            }
            let (x0, y0, _, _, id) = try norm(try num(2), try num(3))
            let (x1, y1, _, _, _) = try norm(try num(4), try num(5))
            if phase == .down { aheadOfLit(id) }
            try h.touch2(phase, x0, y0, x1, y1, panel: id)
        case "hinge":
            guard f.count == 2, let deg = Double(f[1]) else { throw InputError("hinge DEGREES") }
            try h.hinge(deg)
            pollLitFast()
        case "pinch":
            guard f.count == 6 else { throw InputError("pinch X Y FROM TO MS") }
            let (cx, cy, from, to) = (try num(1), try num(2), try num(3) / 2, try num(4) / 2)
            let ms = max(try num(5), 16)
            let steps = max(Int(ms / 16), 1)
            let id = try norm(cx, cy).4
            aheadOfLit(id)
            func at(_ r: Double) throws -> (Double, Double, Double, Double) {
                let (x0, y0, _, _, _) = try norm(cx - r, cy)
                let (x1, y1, _, _, _) = try norm(cx + r, cy)
                return (x0, y0, x1, y1)
            }
            var p = try at(from)
            try h.touch2(.down, p.0, p.1, p.2, p.3, panel: id)
            for i in 1...steps {
                usleep(useconds_t(ms * 1000 / Double(steps)))
                p = try at(from + (to - from) * Double(i) / Double(steps))
                try h.touch2(.move, p.0, p.1, p.2, p.3, panel: id)
            }
            try h.touch2(.up, p.0, p.1, p.2, p.3, panel: id)
        default:
            return false
        }
        return true
    }

    // hubHandle sends one button or key through CoreDevice. Its sends are
    // XPC and need no main thread; the probe that proved them ran on a task.
    func hubHandle(_ h: HubHID, _ f: [Substring]) throws {
        func usage(_ i: Int) throws -> UInt32 {
            guard i < f.count, let v = UInt32(f[i]) else { throw InputError("\(f[0]): argument \(i) is not a number") }
            return v
        }
        if try gesture(f, { p, x, y, _, _, id in try h.touch(p, x, y, panel: id) }) { return }
        if try twoFinger(f, h) { return }
        switch f[0] {
        case "button":
            guard f.count == 2 else { throw InputError("button NAME") }
            switch f[1] {
            case "home": try h.press(consumer: 0x40)
            case "lock": try h.press(consumer: 0x30)
            case "playPause": try h.press(consumer: 0xcd)
            case "appSwitcher":
                try h.press(consumer: 0x40)
                usleep(150_000)
                try h.press(consumer: 0x40)
            default: throw InputError("unknown button \(f[1])")
            }
        case "key":
            let u = try usage(1)
            let shift = f.count > 2 && f[2] == "shift"
            if shift { try h.key(leftShift, down: true) }
            try h.key(u, down: true)
            usleep(30_000)
            try h.key(u, down: false)
            if shift { try h.key(leftShift, down: false) }
        default: // keydown, keyup
            try h.key(try usage(1), down: f[0] == "keydown")
        }
    }

    // warmHinge writes a foldable's hinge to the angle it already reads, once,
    // when the input process starts. The first hinge write in a new input
    // process took about 0.25 s longer than later ones (two relaunches each
    // way, measured from loupe), and that first write is usually a fold
    // someone is watching. Writing the angle the hinge reports moves nothing,
    // where writing a remembered or default angle could fold a phone left
    // half open. A hinge between its rests is left alone (see below). It runs here, on the reader thread, so a fold sent meanwhile
    // waits behind it rather than being undone by it.
    var warmed = false
    func warmHinge() {
        guard !warmed, let h = route() else { return }
        warmed = true
        let t0 = Date()
        do {
            guard let deg = try HingeReader.angle(h.device, seconds: 1) else { return }
            // Only at a rest. On the iPhone Duo (iOS 27.2), a write at 114 or
            // 120 degrees lit the cover for about a second before the inner
            // panel came back, even though it was the angle the hinge read;
            // writes at 0 and 180 left the lit panel alone.
            guard deg <= 1 || deg >= 179 else {
                log(String(format: "hinge not warmed: %.1f degrees is between rests", deg))
                return
            }
            try h.hinge(deg)
            log(String(format: "hinge warmed at %.1f degrees in %.2fs", deg, Date().timeIntervalSince(t0)))
        } catch {
            log("hinge not warmed: \(error)")
        }
    }

    var pasteboard: Result<HubPasteboard, InputError>?
    var orientation: HubOrientation?
    Thread.detachNewThread {
        while let line = readLine() {
            let f = line.split(separator: " ")
            guard !f.isEmpty else { continue }
            var reply = ""
            if f[0] == "route" {
                if route() != nil {
                    reply = "ok hub"
                } else if case .failure(let e) = hub! {
                    reply = "ok legacy \(e)"
                }
                writeReply(reply)
                warmHinge()
                continue
            }
            if f[0] == "hingeangle" {
                if let h = route() {
                    do {
                        reply = "ok " + (try HingeReader.angle(h.device).map { String(format: "%.1f", $0) } ?? "none")
                    } catch { reply = "err \(error)" }
                } else {
                    reply = "err hingeangle needs CoreDevice, which did not open"
                }
                writeReply(reply)
                continue
            }
            // Orientation has its own CoreDevice capability, opened on first
            // use and kept; a failed open is retried on the next command.
            if f[0] == "orient" {
                do {
                    if orientation == nil {
                        switch HubOrientation.open(udid: udid) {
                        case .success(let o): orientation = o
                        case .failure(let e): throw e
                        }
                    }
                    reply = "ok " + (try orientation!.handle(f))
                } catch { reply = "err \(error)" }
                writeReply(reply)
                continue
            }
            if f.count == 2, f[0] == "button", f[1] == "crownUp" || f[1] == "crownDown" {
                do {
                    try hid.turnCrown(down: f[1] == "crownDown")
                    reply = "ok"
                } catch { reply = "err \(error)" }
                writeReply(reply)
                continue
            }
            if f[0] == "hinge", route() == nil {
                reply = hingeLegacy(f)
                writeReply(reply)
                continue
            }
            if ["touch2", "pinch"].contains(f[0]), route() == nil {
                writeReply("err \(f[0]) needs CoreDevice, which did not open")
                continue
            }
            if ["button", "key", "keydown", "keyup", "touch", "tap", "swipe", "touch2", "pinch", "hinge"].contains(f[0]), let h = route() {
                do { try hubHandle(h, f); reply = "ok" } catch { reply = "err \(error)" }
                writeReply(reply)
                continue
            }
            // Not on the main thread: the translator blocks on each request
            // it makes, and nothing says it never needs the main thread to
            // finish one.
            // Neither client carries it: it is a CoreSimulator call on the
            // device, so it works on either route.
            if f[0] == "hwkeyboard" {
                if f.count == 2, f[1] == "on" || f[1] == "off" {
                    do { try setHardwareKeyboard(device, f[1] == "on"); reply = "ok" } catch { reply = "err \(error)" }
                } else {
                    reply = "err hwkeyboard on|off"
                }
                writeReply(reply)
                continue
            }
            // The pasteboard is CoreDevice's too, opened on first use.
            // `pbget` answers `ok <base64>`; `pbset <base64>` sets it. An
            // empty pasteboard is `ok` with nothing after it. `pbsetimg
            // <base64 path>` sets the image in that file; the bytes stay in
            // the file rather than on this line.
            if f[0] == "pbget" || f[0] == "pbset" || f[0] == "pbsetimg" {
                do {
                    if pasteboard == nil { pasteboard = HubPasteboard.open(udid: udid) }
                    let pb = try pasteboard!.get()
                    if f[0] == "pbget" {
                        let b64 = Data(try pb.text().utf8).base64EncodedString()
                        reply = b64.isEmpty ? "ok" : "ok \(b64)"
                    } else if f[0] == "pbsetimg" {
                        guard let data = Data(base64Encoded: f.count > 1 ? String(f[1]) : ""),
                              let path = String(data: data, encoding: .utf8)
                        else { throw InputError("pbsetimg BASE64-PATH") }
                        try pb.setImage(path: path)
                        reply = "ok"
                    } else {
                        guard let data = Data(base64Encoded: f.count > 1 ? String(f[1]) : ""),
                              let text = String(data: data, encoding: .utf8)
                        else { throw InputError("pbset BASE64") }
                        try pb.setText(text)
                        reply = "ok"
                    }
                } catch {
                    // A failed open is retried on the next call rather than
                    // remembered: CoreDevice may simply not have listed the
                    // simulator yet.
                    if case .failure = pasteboard { pasteboard = nil }
                    reply = "err \(error)"
                }
                writeReply(reply)
                continue
            }
            // hit X Y: the element at a point, in points.
            if f[0] == "hit" {
                do {
                    guard f.count == 3, let x = Double(f[1]), let y = Double(f[2]) else { throw InputError("hit X Y") }
                    if tree == nil { tree = try AXTree(device: device) }
                    let data = try JSONSerialization.data(withJSONObject: try tree!.hit(CGPoint(x: x, y: y)), options: [.sortedKeys])
                    reply = "ok " + String(decoding: data, as: UTF8.self)
                } catch { reply = "err \(error)" }
                writeReply(reply)
                continue
            }
            if f[0] == "shot" {
                do {
                    guard f.count == 2,
                          let data = Data(base64Encoded: String(f[1])),
                          let path = String(data: data, encoding: .utf8),
                          !path.isEmpty
                    else { throw InputError("shot BASE64-PATH") }
                    try screenshot(path)
                    reply = "ok"
                } catch { reply = "err \(error)" }
                writeReply(reply)
                continue
            }
            if f[0] == "ui" || f[0] == "front" {
                do { reply = try f[0] == "ui" ? ui() : front() } catch { reply = "err \(error)" }
                writeReply(reply)
                continue
            }
            DispatchQueue.main.sync {
                do { reply = try handle(f) } catch { reply = "err \(error)" }
            }
            writeReply(reply)
        }
        exit(0)
    }
    dispatchMain()
}

// writeReply is the one place a reply goes out on the input line protocol.
// The reader takes one line per reply, and CoreDevice's error text can run
// over several lines, which would put the extra lines in front of the next
// command's reply. CR, LF and CRLF (one Character in Swift) become spaces.
func writeReply(_ reply: String) {
    let line = reply.map { $0.isNewline ? " " : String($0) }.joined()
    print(line)
    fflush(stdout)
}
