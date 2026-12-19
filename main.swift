// simcap streams one iOS simulator's screen as H.264, in scrcpy's video wire
// format, so the Go side reads it with the same parser it uses for a device:
// a 64-byte device name, 12 bytes of codec meta, then a 12-byte header per
// packet with the config and keyframe flags in bits 63 and 62.
//
//   simcap <udid> [-bitrate bps] [-fps n]
//   simcap <udid> -input       inject input instead; see input.swift
//   simcap <udid> -pasteboard  print the pasteboard on each change; see pasteboard.swift
//   simcap -caps               print what this build can do, one per line
//   simcap -hostpasteboard     mirror this Mac's own pasteboard; see hostpasteboard.swift
//   simcap -devices            list physical iPhones and their HID capabilities; see devices.swift
//   simcap <udid> -phone [name] stream a physical iPhone on a cable instead; see phone.swift
//   simcap <identifier> -phone-input  a physical iPhone's input; see phoneinput.swift
//   simcap <identifier> -phone-wifi [name]  stream a physical iPhone over Wi-Fi; see wifi.swift
//   simcap <identifier> -phone-wifi [name] -hevc  the same, plus the phone's HEVC on fd 3
//
// The framebuffer is reached through CoreSimulator and SimulatorKit, which are
// private and move with Xcode, so this is built on its own rather than by
// `make build`.
//
// Two things it must do that a change-driven capture does not: send a frame at
// startup, because a static screen composites nothing and the viewer would
// wait forever (trap 22's blank canvas), and keep re-encoding on an idle floor
// (once a second when nothing changed, and on the keyframe interval) so a
// keyframe is always within reach. It exits when stdin closes, which is
// how the parent says it is done. A byte of 17 on stdin, scrcpy's
// TYPE_RESET_VIDEO, forces the next frame to be a keyframe. A byte of 0x80
// followed by a big-endian u32 sets the average bitrate on the running
// encoder, which scrcpy has no way to do. A byte of 0x81 followed by a
// big-endian u16 sets the longest edge, 0 for the -maxsize flag's. With -remote,
// bytes 0x82 (gate u8), 0x83 (keyframe), 0x84 (cap u32) and 0x85 (longest edge
// u16) drive a second encoder on fd 4; see encoder.swift.

import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import ObjectiveC
import VideoToolbox

// MARK: - arguments

var args = Array(CommandLine.arguments.dropFirst())
func flag(_ name: String, _ def: Int) -> Int {
    guard let i = args.firstIndex(of: name), i + 1 < args.count, let v = Int(args[i + 1]) else { return def }
    args.removeSubrange(i...(i + 1))
    return v
}
// -caps lets the server tell a build with input from an older one, which
// would read -input as nothing and start streaming video into the reply pipe.
// A build against Xcode 26's CoreDevice leaves out the simulator pasteboard,
// which needs Xcode 27's (COREDEVICE_27 in the Makefile).
if args == ["-caps"] {
#if COREDEVICE_27
    print("video\ninput\nui\nroute\nbitrate\nresize\npasteboard\npasteboardimage\nhit\ndevices\nphone\nphoneinput\nphonewifi\nphonehevc\nhostpasteboard\nremote")
#else
    print("video\ninput\nui\nroute\nbitrate\nresize\nhit\ndevices\nphone\nphoneinput\nphonewifi\nphonehevc\nhostpasteboard\nremote")
#endif
    exit(0)
}
// Before CoreSimulator is loaded: a physical device needs none of it.
if args.first == "-devices" {
    runDevices(Array(args.dropFirst()))
}
if args == ["-hostpasteboard"] {
    runHostPasteboard()
}
if args.count == 3, args[1] == "-phone-ax-probe" {
    runPhoneAXProbe(identifier: args[0], service: args[2])
}
if args.count == 2, args[1] == "-phone-input" {
    runPhoneInput(identifier: args[0])
}
if args.count == 2, args[1] == "-pasteboard" {
    runPasteboardWatch(udid: args[0])
}
let inputMode = args.contains("-input")
args.removeAll { $0 == "-input" }
// -hevc, with -phone-wifi: also write the phone's own HEVC, undecoded, to fd 3
// in the same wire format as stdout's H.264 (wifi.swift, "passthrough").
let hevcOut = args.contains("-hevc")
args.removeAll { $0 == "-hevc" }
// -remote, with a simulator: a second H.264 track on fd 4, held until stdin
// opens its gate (0x82). See encoder.swift.
let remoteOut = args.contains("-remote")
args.removeAll { $0 == "-remote" }
// A var because stdin can change it; a session rebuilt for a new shape keeps
// the rate last set rather than going back to the flag's.
var bitRate = flag("-bitrate", 8_000_000)
let maxFPS = flag("-fps", 60)
// Longest edge of the encoded picture, 0 for the framebuffer's own size. The
// framebuffer is 1206x2622 on an iPhone 17, six times the pixels of a phone
// capped at 1080, and at that size a keyframe took 176ms to write to a viewer.
let flagMaxSize = max(0, flag("-maxsize", 0))
// A var because stdin can lower it on a slow link (0x81); a rebuild for a new
// shape keeps the size last set, as bitRate does.
var maxSize = flagMaxSize // the Encoder keeps its own copy; this seeds it
// Seconds between keyframes. A viewer that sheds a frame asks for one, so this
// only bounds the wait when nobody asks.
let keyframeSecs = max(1, flag("-keyint", 1))
// The remote encoder's highest quality, 0-100 (VideoToolbox Quality x 100). It
// starts here and QualitySteer (budget.swift) lowers it to hold frames to the
// rate cap from stdin (0x84). 60 kept a scrolling 664x1440 list near
// 0.9-1.9 Mbps in an offline test. The default is 80 so a still screen settles
// crisper; the steer and the budget (budget.swift) still hold the cap.
let remoteQuality = Double(min(100, max(1, flag("-remote-quality", 80)))) / 100
// -remote-budget-ms is how much link time the remote track may queue in a
// burst before it skips captures (budget.swift); 0 turns the budget off.
// SIMCAP_REMOTE_BUDGET_MS sets the default, for the stream bench.
let remoteBudgetMs = max(0, flag("-remote-budget-ms", Int(ProcessInfo.processInfo.environment["SIMCAP_REMOTE_BUDGET_MS"] ?? "") ?? 50))
guard let udid = args.first else {
    FileHandle.standardError.write("usage: simcap <udid> [-bitrate bps] [-fps n] [-maxsize px] [-keyint s] [-input]\n".data(using: .utf8)!)
    exit(2)
}

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write("simcap: \(msg)\n".data(using: .utf8)!)
    exit(1)
}
@Sendable func log(_ msg: String) {
    FileHandle.standardError.write("simcap: \(msg)\n".data(using: .utf8)!)
}

// Before CoreSimulator is loaded, and after the flags the encoder reads.
if args.count >= 2, args[1] == "-phone" {
    runPhone(udid: args[0], name: args.count > 2 ? args[2] : "")
}
if args.count >= 2, args[1] == "-phone-wifi" {
    runPhoneWifi(identifier: args[0], name: args.count > 2 ? args[2] : "")
}

if remoteOut { startRemote(bitRate: 4_000_000) }

// MARK: - private frameworks

func developerDir() -> String {
    if let d = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] { return d }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
    p.arguments = ["-p"]
    let out = Pipe()
    p.standardOutput = out
    try? p.run()
    p.waitUntilExit()
    let s = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return s.isEmpty ? "/Applications/Xcode.app/Contents/Developer" : s
}

let devDir = developerDir()
let coreSim = "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator"
if dlopen(coreSim, RTLD_NOW | RTLD_GLOBAL) == nil { fail("dlopen \(coreSim): \(String(cString: dlerror()))") }
// SimulatorKit has lived under Developer/Library/PrivateFrameworks and, in
// Xcode 27, under Contents/SharedFrameworks. Neither is promised.
let simKits = [
    devDir + "/../SharedFrameworks/SimulatorKit.framework/SimulatorKit",
    devDir + "/Library/PrivateFrameworks/SimulatorKit.framework/SimulatorKit",
]
if !simKits.contains(where: { dlopen($0, RTLD_NOW | RTLD_GLOBAL) != nil }) {
    fail("SimulatorKit not found under \(devDir)")
}

// Calls a selector taking (arg, NSError**) or (NSError**) and returning an object.
func callWithError(_ target: AnyObject, _ sel: Selector, _ arg: AnyObject?) -> AnyObject? {
    let isClass = object_isClass(target)
    let cls: AnyClass = isClass ? object_getClass(target)! : type(of: target)
    guard let m = isClass ? class_getClassMethod(target as? AnyClass, sel) : class_getInstanceMethod(cls, sel) else {
        return nil
    }
    let imp = method_getImplementation(m)
    var err: NSError?
    if let arg {
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject, AutoreleasingUnsafeMutablePointer<NSError?>) -> Unmanaged<AnyObject>?
        return withUnsafeMutablePointer(to: &err) { p in
            unsafeBitCast(imp, to: Fn.self)(target, sel, arg, AutoreleasingUnsafeMutablePointer(p))?.takeUnretainedValue()
        }
    }
    typealias Fn = @convention(c) (AnyObject, Selector, AutoreleasingUnsafeMutablePointer<NSError?>) -> Unmanaged<AnyObject>?
    return withUnsafeMutablePointer(to: &err) { p in
        unsafeBitCast(imp, to: Fn.self)(target, sel, AutoreleasingUnsafeMutablePointer(p))?.takeUnretainedValue()
    }
}

guard let ctxClass = NSClassFromString("SimServiceContext"),
      let ctx = callWithError(ctxClass, NSSelectorFromString("sharedServiceContextForDeveloperDir:error:"), devDir as NSString),
      let set = callWithError(ctx, NSSelectorFromString("defaultDeviceSetWithError:"), nil) as? NSObject,
      let devices = set.value(forKey: "devices") as? [NSObject]
else { fail("no CoreSimulator device set") }

guard let device = devices.first(where: { ($0.value(forKey: "UDID") as? NSUUID)?.uuidString == udid.uppercased() })
else { fail("no simulator \(udid)") }
let deviceName = (device.value(forKey: "name") as? String) ?? "Simulator"
guard (device.value(forKey: "state") as? NSNumber)?.intValue == 3 else { fail("\(deviceName) is not booted") }

guard let io = device.perform(NSSelectorFromString("io"))?.takeUnretainedValue() as? NSObject else {
    fail("device has no io client")
}

func displayDescriptors() -> [NSObject] {
    guard let ports = io.value(forKey: "deviceIOPorts") as? [NSObject] else { return [] }
    return ports.compactMap { port in
        guard let id = port.perform(NSSelectorFromString("portIdentifier"))?.takeUnretainedValue(),
              "\(id)" == "com.apple.framebuffer.display",
              let desc = port.perform(NSSelectorFromString("descriptor"))?.takeUnretainedValue() as? NSObject,
              desc.responds(to: NSSelectorFromString("framebufferSurface"))
        else { return nil }
        return desc
    }
}

var descriptors = displayDescriptors()
if descriptors.isEmpty {
    io.perform(NSSelectorFromString("updateIOPorts"))
    descriptors = displayDescriptors()
}
guard !descriptors.isEmpty else { fail("no framebuffer display port") }

// The main display is the lit one where CoreDevice says which that is (see
// displays.swift), and otherwise the largest surface. A phone has one; the
// others are overlays or external displays. turn is how far the surface is
// turned clockwise to stand upright. On a foldable, chooseSurface
// (panels.swift) holds the last lit panel while CoreDevice names none, so a
// fold never streams a panel unturned. id is the chosen panel's screenID,
// which input aims each touch at, so a touch lands on the panel the stream
// shows rather than the one CoreDevice last named.
func currentSurface() -> (surf: IOSurface, turn: Int, id: UInt32)? {
    let surfs: [IOSurface] = descriptors.compactMap { d in
        d.perform(NSSelectorFromString("framebufferSurface")).map { unsafeBitCast($0.takeUnretainedValue(), to: IOSurface.self) }
    }
    let h = litHistory()
    let cands = surfs.map { s in Candidate(width: s.width, height: s.height, black: { surfaceIsBlack(s) }) }
    guard let pick = chooseSurface(cands, panels: panelCount(), lit: h.lit, lastLit: h.last,
                                   unknownFor: h.unknownFor, specs: panelSpecsBuiltIn())
    else { return nil }
    return (surfs[pick.index], pick.turn, pick.id)
}

// surfaceIsBlack reads a 32-bit surface read-only and says whether it is
// solid black. Any other format reads as not black.
func surfaceIsBlack(_ s: IOSurface) -> Bool {
    guard s.bytesPerElement == 4, s.lock(options: .readOnly, seed: nil) == kIOReturnSuccess else { return false }
    defer { s.unlock(options: .readOnly, seed: nil) }
    return isSolidBlack(s.baseAddress, width: s.width, height: s.height, bytesPerRow: s.bytesPerRow)
}

loadPanelSpecs(device: device)
watchLitDisplay(udid: udid)

streamName = deviceName

if inputMode {
    runInput(device: device, udid: udid) {
        guard let s = currentSurface() else { return (0, 0, 0, 0) }
        return (s.surf.width, s.surf.height, s.turn, s.id)
    }
}

// On a foldable, black frames are held back for up to 350ms from a switch
// (panels.swift), so the viewer keeps the old panel's picture instead of a
// black keyframe while the new one lights. A switch is a change in the lit
// panel or the streamed surface, or the streamed surface going black, which
// is the first sign of a fold this process sees: the hinge write lands in
// the input process. Only a change of surface restarts an open window.
var lastStreamed: (surf: IOSurface, black: Bool)?
var skipWindow: UInt64?
var lastLitSeen: LitDisplay?
func holdBlack(_ surf: IOSurface) -> Bool {
    guard panelCount() >= 2 else { return false }
    let now = DispatchTime.now().uptimeNanoseconds
    let black = surfaceIsBlack(surf)
    let lit = litDisplay()
    let moved = lastStreamed.map { $0.surf.width != surf.width || $0.surf.height != surf.height } ?? false
    if moved {
        skipWindow = now
    } else if lit != lastLitSeen || (black && lastStreamed?.black == false) {
        if skipWindow.map({ now - $0 >= blackSkipNanos }) ?? true { skipWindow = now }
    }
    if black && lastStreamed?.black == false { pollLitFast() }
    lastLitSeen = lit
    lastStreamed = (surf, black)
    return skipBlack(black, windowStart: skipWindow, now: now)
}

// The surface, seed and turn of the last picture the main encoder took, which
// the idle floor compares against (idle.swift). The seed is read before the
// capture, so a write landing during one reads as a change next tick rather
// than being missed. The floor reads the seed off lastSurf rather than calling
// currentSurface, which walks the descriptors, on every tick: in a trial that
// did, simcap's own CPU rose while the encoder service's fell. A new surface
// or turn fires the composite callback, and the refresh catches anything that
// does not.
var lastShot: IdleShot?
var lastSurf: IOSurface?
func idleShot(_ s: (surf: IOSurface, turn: Int, id: UInt32)) -> IdleShot {
    IdleShot(id: IOSurfaceGetID(s.surf), seed: IOSurfaceGetSeed(s.surf), turn: s.turn)
}

// Coalesces composite callbacks: at most one capture is queued, and captures
// are spaced by the frame interval.
var pending = false
func schedule() {
    encodeQueue.async {
        if pending { return }
        pending = true
        let now = DispatchTime.now().uptimeNanoseconds
        let wait = lastEncode + minGap > now ? lastEncode + minGap - now : 0
        encodeQueue.asyncAfter(deadline: .now() + .nanoseconds(Int(wait))) {
            pending = false
            autoreleasepool {
                guard let s = currentSurface(), !holdBlack(s.surf) else { return }
                let shot = idleShot(s)
                let before = mainEncoder.frames
                encode(s.surf, s.turn)
                if mainEncoder.frames != before { lastShot = shot; lastSurf = s.surf }
            }
        }
    }
}

// MARK: - wiring

let register = NSSelectorFromString("registerScreenCallbacksWithUUID:callbackQueue:frameCallback:surfacesChangedCallback:propertiesChangedCallback:")
let callbackQueue = DispatchQueue(label: "simcap.callbacks")
for d in descriptors where d.responds(to: register) {
    let changed: @convention(block) () -> Void = { schedule() }
    let props: @convention(block) () -> Void = {}
    typealias Fn = @convention(c) (AnyObject, Selector, AnyObject, AnyObject, AnyObject, AnyObject, AnyObject) -> Void
    let imp = class_getMethodImplementation(type(of: d), register)!
    unsafeBitCast(imp, to: Fn.self)(d, register, NSUUID(), callbackQueue, changed as AnyObject, changed as AnyObject, props as AnyObject)
}

// The idle floor: a static screen composites nothing, so every 250ms look at
// what is there. That is what gets a frame out at startup and keeps frames
// and keyframes coming on a screen nobody is touching. A surface whose seed
// has moved is encoded at once; an unchanged one only for a refresh about
// once a second and when the keyframe interval falls due (idle.swift). A
// keyframe asked for (byte 17, a joining viewer) does not wait for any of
// this: onKeyRequest captures at once. A panel lighting on a fold composites
// nothing either, so on a foldable the floor drops to 50ms while pollLitFast's
// window is open, encoding every time, and the new panel is seen as soon as
// it lights rather than up to 250ms later. Between folds it still looks every
// 50ms for the streamed panel going black, the first sign of one, without
// encoding.
let idleTick: UInt64 = panelCount() >= 2 ? 50_000_000 : 250_000_000
let idleRefresh: UInt64 = 1_000_000_000
let idle = DispatchSource.makeTimerSource(queue: encodeQueue)
idle.schedule(deadline: .now(), repeating: .nanoseconds(Int(idleTick)))
idle.setEventHandler {
    let fast = litPollingFast()
    let floor: UInt64 = fast ? 50_000_000 : 250_000_000
    let now = DispatchTime.now().uptimeNanoseconds
    let keyAt = mainEncoder.lastKeyAt
    let seen = lastSurf.flatMap { surf in lastShot.map { IdleShot(id: $0.id, seed: IOSurfaceGetSeed(surf), turn: $0.turn) } }
    let action = idleAction(sinceEncode: now - lastEncode, sinceKey: now > keyAt ? now - keyAt : 0, tick: idleTick,
                            floor: floor, refresh: idleRefresh, keyInterval: UInt64(keyframeSecs) * 1_000_000_000,
                            keyPending: mainEncoder.forceKey, fast: fast,
                            last: lastShot, now: seen)
    switch action {
    case .key: mainEncoder.forceKey = true; schedule(); return
    case .encode: schedule(); return
    case .skip: break
    }
    if panelCount() >= 2, lastStreamed?.black == false, let s = currentSurface(), surfaceIsBlack(s.surf) { schedule() }
}
idle.resume()

onKeyRequest = schedule
onRemoteWake = schedule
onLitChange = schedule
startControl()

dispatchMain()
