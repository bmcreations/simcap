// The H.264 encoder and scrcpy's video wire format, shared by a simulator's
// framebuffer (main.swift) and a physical iPhone's screen capture (phone.swift).
// Whoever feeds it sets streamName, then calls startControl and encodePixels.

import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import VideoToolbox

// MARK: - output

// The name in the stream header: the simulator's or the phone's.
var streamName = "iPhone"

let writeLock = NSLock()

func be64(_ v: UInt64) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
func be32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }

let flagConfig: UInt64 = 1 << 63
let flagKey: UInt64 = 1 << 62

let startCode = Data([0, 0, 0, 1])
let encodeQueue = DispatchQueue(label: "simcap.encode", qos: .userInteractive)
let t0 = DispatchTime.now().uptimeNanoseconds

// makePool makes a pool of w x h buffers backed by IOSurfaces, NV12 unless the
// caller asks for the format of the pictures it will hold.
func makePool(_ w: Int, _ h: Int, format: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) -> CVPixelBufferPool {
    let attrs: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: format,
        kCVPixelBufferWidthKey: w,
        kCVPixelBufferHeightKey: h,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
    ]
    var pool: CVPixelBufferPool?
    guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess, let pool else {
        fail("CVPixelBufferPoolCreate \(w)x\(h)")
    }
    return pool
}

// MARK: - encoder

// One H.264 session with its own turn, scale, parameter-set memory and output
// fd. The main instance writes to stdout; everything on it runs on
// encodeQueue, which owns the session.
final class Encoder {
    let out: FileHandle
    var bitRate: Int
    var maxSize: Int
    let flagMaxSize: Int
    var session: VTCompressionSession?
    var width = 0, height = 0          // the framebuffer's
    var turn = 0                       // clockwise degrees to stand it upright
    var outWidth = 0, outHeight = 0    // the encoded picture's
    var scaler: VTPixelTransferSession?
    var scaledPool: CVPixelBufferPool?
    var rotator: VTPixelRotationSession?
    var rotatedPool: CVPixelBufferPool?
    // The pixel format of the pictures the session was last given, so a turned
    // copy of one can stay in that format (makeScaler).
    var sourceFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    var lastParams = Data()
    var forceKey = true
    var lastEncode: UInt64 = 0
    var frames = 0
    // When the last keyframe came out of the session, whether forced or by the
    // keyframe interval. Set in annexB on the session's thread, so under keyLock.
    private var keyAt: UInt64 = 0
    private let keyLock = NSLock()
    var lastKeyAt: UInt64 {
        keyLock.lock()
        defer { keyLock.unlock() }
        return keyAt
    }
    // The remote track: its own header name, a config packet before every
    // keyframe, quality steered to a rate cap, and a gate that holds it.
    let remote: Bool
    var gateOpen = false
    // The remote track's frame budget (budget.swift). The encode callback
    // spends it on another thread, so budgetLock guards it.
    var budget = RateBudget(rateBps: 1, depthMs: 0, now: 0)
    let budgetLock = NSLock()
    var budgetWakePending = false
    // The remote encoder's Quality, steered from its frame sizes (budget.swift),
    // also under budgetLock; appliedQ is what the session has, on encodeQueue.
    var steer = QualitySteer(rateBps: 1, maxQ: 1)
    var appliedQ = 0.0
    // Asks for a capture at once; the remote encoder's is onRemoteWake.
    var wake: () -> Void = { onKeyRequest() }

    init(out: FileHandle, bitRate: Int, maxSize: Int, flagMaxSize: Int, remote: Bool = false) {
        self.out = out
        self.remote = remote
        self.bitRate = bitRate
        self.maxSize = maxSize
        self.flagMaxSize = flagMaxSize
        if remote {
            budget = RateBudget(rateBps: bitRate, depthMs: remoteBudgetMs, now: DispatchTime.now().uptimeNanoseconds)
            steer = QualitySteer(rateBps: bitRate, maxQ: remoteQuality)
        }
    }

    func write(_ data: Data) {
        writeLock.lock()
        defer { writeLock.unlock() }
        do { try out.write(contentsOf: data) } catch { exit(0) } // the reader is gone
    }

    func packet(pts: UInt64, flags: UInt64, _ payload: Data) {
        write(be64(pts | flags) + be32(UInt32(payload.count)) + payload)
    }

    func annexB(_ sbuf: CMSampleBuffer) {
        guard let block = CMSampleBufferGetDataBuffer(sbuf), let fmt = CMSampleBufferGetFormatDescription(sbuf) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sbuf, createIfNecessary: false) as? [[CFString: Any]]
        let key = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        let pts = UInt64(max(0, CMSampleBufferGetPresentationTimeStamp(sbuf).seconds) * 1_000_000)
        if key {
            keyLock.lock()
            keyAt = DispatchTime.now().uptimeNanoseconds
            keyLock.unlock()
        }

        var nalLen: Int32 = 4
        if key {
            var params = Data()
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                               nalUnitHeaderLengthOut: &nalLen)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                   parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                   nalUnitHeaderLengthOut: nil)
                guard let ptr else { continue }
                let ps = Data(bytes: ptr, count: size)
                // The remote encoder's SPS has no VUI; without one a browser
                // decoder holds up to 8 pictures before output (sps.swift).
                params += startCode + (remote ? spsNoReorder(ps) ?? ps : ps)
            }
            if params != lastParams || remote {
                lastParams = params
                packet(pts: 0, flags: flagConfig, params)
            }
        }

        var total = 0
        var raw: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &total,
                                          dataPointerOut: &raw) == noErr, let raw else { return }
        var payload = Data(capacity: total)
        var off = 0
        let n = Int(nalLen)
        while off + n <= total {
            var len = 0
            for i in 0..<n { len = len << 8 | Int(UInt8(bitPattern: raw[off + i])) }
            off += n
            guard off + len <= total else { break }
            payload += startCode
            payload.append(UnsafeRawPointer(raw + off).assumingMemoryBound(to: UInt8.self), count: len)
            off += len
        }
        packet(pts: pts, flags: key ? flagKey : 0, payload)
        if remote {
            budgetLock.lock()
            let now = DispatchTime.now().uptimeNanoseconds
            budget.spend(payload.count, now: now)
            let restored = !key && steer.observe(payload.count, now: now)
            budgetLock.unlock()
            // The steer just went back to full quality on a still picture. A
            // still screen composites nothing, so no capture is coming to carry
            // it, and the idle floor's next refresh is a second away: ask for
            // one now. It cannot loop: restored needs q below maxQ, and this
            // capture's frame (a big one, or the picture is already crisp)
            // finds it at maxQ.
            if restored { encodeQueue.async { [self] in if gateOpen { wake() } } }
        }
    }

    func makeSession(_ w: Int, _ h: Int) {
        var s: VTCompressionSession?
        // The remote encoder runs without low-latency rate control: that mode
        // rejects Quality (-12900) on this Mac's hardware encoder, and encode
        // time is the same without it (about 8 ms a frame at 664x1440, 60 fps).
        let spec: [CFString: Any] = remote ? [:] : [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: kCMVideoCodecType_H264,
                                            encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
                                            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                            compressionSessionOut: &s)
        guard st == noErr, let s else { fail("VTCompressionSessionCreate: \(st)") }
        var props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_ExpectedFrameRate: maxFPS,
        ]
        if remote {
            // Quality steered from frame size (QualitySteer), and no
            // DataRateLimits: VideoToolbox ignores Quality while a limit is set.
            // The frame budget bounds what a single frame can cost.
            budgetLock.lock()
            appliedQ = steer.q
            budgetLock.unlock()
            props[kVTCompressionPropertyKey_Quality] = appliedQ
            // Left unset, VideoToolbox puts in a keyframe every 2-3 s on its
            // own. At a 2 Mbps cap each one is 20-60 KB, 100-250 ms of link,
            // and the bench counted about 20 a minute, each a stall.
            props[kVTCompressionPropertyKey_MaxKeyFrameInterval] = Int32.max
            props[kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration] = 0.0
        } else {
            props[kVTCompressionPropertyKey_AverageBitRate] = bitRate
            props[kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration] = Double(keyframeSecs)
        }
        for (k, v) in props { VTSessionSetProperty(s, key: k, value: v as CFTypeRef) }
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
    }

    // makeScaler prepares the turn and the downscale for a framebuffer of w x h,
    // or clears them when the picture is encoded at its own size and upright.
    // The turn is a VTPixelRotationSession into an upright buffer, since the
    // transfer session only scales; the scale then runs on the upright picture.
    func makeScaler(_ w: Int, _ h: Int, _ t: Int) {
        if let s = scaler { VTPixelTransferSessionInvalidate(s) }
        if let r = rotator { VTPixelRotationSessionInvalidate(r) }
        scaler = nil
        scaledPool = nil
        rotator = nil
        rotatedPool = nil
        let (uw, uh) = turned(w, h, t)
        if t != 0 {
            var r: VTPixelRotationSession?
            guard VTPixelRotationSessionCreate(nil, &r) == noErr, let r else {
                fail("VTPixelRotationSessionCreate")
            }
            let rotation: CFString = switch t {
            case 90: kVTRotation_CW90
            case 180: kVTRotation_180
            default: kVTRotation_CCW90
            }
            VTSessionSetProperty(r, key: kVTPixelRotationPropertyKey_Rotation, value: rotation)
            rotator = r
            // Turned in the source's own format (BGRA on the simulator path), not
            // NV12: the rotator's BGRA-to-NV12 step drops every other chroma
            // sample, and the scaler after it can only average what is left.
            // Left as BGRA, the scaler does the conversion while it scales and
            // averages the chroma under each output sample. Measured on this Mac
            // with a red/blue checkerboard turned and halved: NV12 first gave
            // Cb/Cr 90/241 (one colour picked), BGRA first 153/195 (the mix).
            rotatedPool = makePool(uw, uh, format: sourceFormat)
        }
        guard (outWidth, outHeight) != (uw, uh) else { return }
        var s: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &s) == noErr, let s else {
            fail("VTPixelTransferSessionCreate")
        }
        VTSessionSetProperty(s, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
        scaler = s
        scaledPool = makePool(outWidth, outHeight)
    }

    // The stream header needs dimensions, so it goes out with the first surface.
    func writeHeader(_ w: Int, _ h: Int) {
        var name = Data((remote ? "remote" : streamName).utf8.prefix(63))
        name += Data(count: 64 - name.count)
        write(name + be32(0x6832_3634) + be32(UInt32(w)) + be32(UInt32(h))) // "h264"
    }

    func encode(_ surf: IOSurface, _ t: Int) {
        var pb: Unmanaged<CVPixelBuffer>?
        guard CVPixelBufferCreateWithIOSurface(nil, surf, nil, &pb) == kCVReturnSuccess, let pixels = pb?.takeRetainedValue() else {
            return
        }
        encodePixels(pixels, t)
    }

    // ensureSession starts the session on the first picture and rebuilds it
    // when the framebuffer's shape changes. t is the turn from upright.
    func ensureSession(_ w: Int, _ h: Int, _ t: Int) {
        let (uw, uh) = turned(w, h, t)
        if session == nil {
            width = w; height = h; turn = t
            (outWidth, outHeight) = scaledSize(uw, uh, maxSize)
            writeHeader(outWidth, outHeight)
            makeScaler(w, h, t)
            makeSession(outWidth, outHeight)
            log("\(remote ? "remote" : streamName) \(w)x\(h) turned \(t) as \(outWidth)x\(outHeight) \(bitRate)bps \(maxFPS)fps\(remote ? " budget \(remoteBudgetMs)ms" : "")")
        } else if w != width || h != height || t != turn {
            // Rotation, a resize, or a fold onto another panel. The wire has no
            // way to re-announce size mid-stream except through the SPS, which
            // the config packet carries.
            rebuild(w, h, t)
            log("\(remote ? "remote " : "")now \(w)x\(h) turned \(t) as \(outWidth)x\(outHeight)")
        }
    }

    // encodePixels encodes one picture turned t degrees clockwise from upright.
    // Runs on encodeQueue, which owns the session.
    func encodePixels(_ captured: CVPixelBuffer, _ t: Int) {
        sourceFormat = CVPixelBufferGetPixelFormatType(captured)
        ensureSession(CVPixelBufferGetWidth(captured), CVPixelBufferGetHeight(captured), t)
        var pixels = captured
        if let rotator, let rotatedPool {
            var out: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, rotatedPool, &out) == kCVReturnSuccess, let out,
                  VTPixelRotationSessionRotateImage(rotator, pixels, out) == noErr else { return }
            pixels = out
        }
        let upright = pixels
        if let scaler, let scaledPool {
            var out: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, scaledPool, &out) == kCVReturnSuccess, let out,
                  VTPixelTransferSessionTransferImage(scaler, from: pixels, to: out) == noErr else { return }
            pixels = out
        }
        submit(pixels)
        remoteEncoder?.encodeRemote(upright, scaled: pixels, size: (outWidth, outHeight))
    }

    // encodeRemote feeds the remote encoder the main encoder's upright picture
    // and, when both encode at one size, its scaled one too. The session and
    // header are set up while the gate is held, so the reader has the size
    // early, but nothing is scaled or encoded until it opens.
    func encodeRemote(_ upright: CVPixelBuffer, scaled: CVPixelBuffer, size: (Int, Int)) {
        sourceFormat = CVPixelBufferGetPixelFormatType(upright)
        ensureSession(CVPixelBufferGetWidth(upright), CVPixelBufferGetHeight(upright), 0)
        guard gateOpen else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        budgetLock.lock()
        let allowed = budget.allow(now)
        let wait = budget.untilClear()
        budgetLock.unlock()
        guard allowed else {
            // Skip this capture, and take one as soon as the debt clears so the
            // last change is not left waiting for the 250 ms idle floor.
            if !budgetWakePending {
                budgetWakePending = true
                encodeQueue.asyncAfter(deadline: .now() + .nanoseconds(Int(wait))) { [self] in
                    budgetWakePending = false
                    wake()
                }
            }
            return
        }
        var pixels = upright
        if (outWidth, outHeight) == size {
            pixels = scaled
        } else if let scaler, let scaledPool {
            var out: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, scaledPool, &out) == kCVReturnSuccess, let out,
                  VTPixelTransferSessionTransferImage(scaler, from: upright, to: out) == noErr else { return }
            pixels = out
        }
        submit(pixels)
    }

    // submit hands one prepared picture to the session.
    func submit(_ pixels: CVPixelBuffer) {
        // t0 first: a global outside main.swift is set on first use, so reading
        // it after now would put it later than now and the subtraction would trap.
        let start = t0
        let now = DispatchTime.now().uptimeNanoseconds
        let pts = CMTime(value: CMTimeValue((now - start) / 1000), timescale: 1_000_000)
        let opts: [CFString: Any]? = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] : nil
        forceKey = false
        lastEncode = now
        if remote, let s = session {
            budgetLock.lock()
            let q = steer.q
            budgetLock.unlock()
            if q != appliedQ {
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_Quality, value: q as CFTypeRef)
                appliedQ = q
            }
        }
        frames += 1
        VTCompressionSessionEncodeFrame(session!, imageBuffer: pixels, presentationTimeStamp: pts, duration: .invalid,
                                        frameProperties: opts as CFDictionary?, infoFlagsOut: nil) { [self] st, _, sbuf in
            if st == noErr, let sbuf { annexB(sbuf) }
        }
    }

    // setGate opens or holds the remote encoder. Opening captures at once.
    func setGate(_ open: Bool) {
        guard open != gateOpen else { return }
        gateOpen = open
        log("remote gate \(open ? "open" : "held")")
        if open { wake() }
    }

    // setCap sets the remote encoder's rate cap, live.
    func setCap(_ bps: Int) {
        bitRate = bps
        budgetLock.lock()
        budget.setRate(bps, now: DispatchTime.now().uptimeNanoseconds)
        steer.setRate(bps)
        let q = steer.q
        budgetLock.unlock()
        log("remote cap \(bps)bps quality \(String(format: "%.2f", q))")
    }

    // setBitRate changes the running encoder's target. Runs on encodeQueue, which
    // owns the session.
    func setBitRate(_ bps: Int) {
        bitRate = bps
        guard let s = session else { return }
        let st = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as CFTypeRef)
        log("bitrate \(bps)bps\(st == noErr ? "" : " failed: \(st)")")
    }

    // rebuild starts a new encoder session for a w x h framebuffer turned t, whose
    // first frame is a keyframe carrying the new SPS. Runs on encodeQueue.
    func rebuild(_ w: Int, _ h: Int, _ t: Int) {
        VTCompressionSessionInvalidate(session!)
        width = w; height = h; turn = t
        let (uw, uh) = turned(w, h, t)
        (outWidth, outHeight) = scaledSize(uw, uh, maxSize)
        makeScaler(w, h, t)
        makeSession(outWidth, outHeight)
        forceKey = true
    }

    // setMaxSize changes the longest edge, 0 meaning the -maxsize flag's, and
    // rebuilds the session only when the encoded size would change. It goes
    // through the same path as a rotation: viewers see a new SPS and a keyframe.
    // The stdout encoder stays under the flag; the remote one may go above it,
    // up to the framebuffer's own size (resolveMaxSize). Runs on encodeQueue.
    func setMaxSize(_ px: Int) {
        maxSize = resolveMaxSize(px, flagMax: flagMaxSize, remote: remote)
        guard session != nil else { return }
        let (uw, uh) = turned(width, height, turn)
        let size = scaledSize(uw, uh, maxSize)
        guard size != (outWidth, outHeight) else { return }
        rebuild(width, height, turn)
        log("maxsize \(maxSize): now \(outWidth)x\(outHeight)")
        wake()
    }
}

// The stdout encoder, which the simulator and phone paths feed.
let mainEncoder = Encoder(out: FileHandle.standardOutput, bitRate: bitRate, maxSize: maxSize, flagMaxSize: flagMaxSize)

// The remote encoder, on fd 4 with -remote; nil without. Its gate starts held.
var remoteEncoder: Encoder?
// Set by the simulator path: capture now. The remote encoder's wake-up.
var onRemoteWake: () -> Void = {}

func startRemote(bitRate: Int) {
    if fcntl(4, F_GETFD) == -1 { fail("-remote writes to fd 4, which is not open") }
    let r = Encoder(out: FileHandle(fileDescriptor: 4, closeOnDealloc: false), bitRate: bitRate, maxSize: flagMaxSize,
                    flagMaxSize: flagMaxSize, remote: true)
    r.wake = { onRemoteWake() }
    remoteEncoder = r
}

// Callers outside this file pace captures by the main encoder's last frame.
var lastEncode: UInt64 {
    get { mainEncoder.lastEncode }
    set { mainEncoder.lastEncode = newValue }
}
func encode(_ surf: IOSurface, _ t: Int) { mainEncoder.encode(surf, t) }
func encodePixels(_ captured: CVPixelBuffer, _ t: Int) { mainEncoder.encodePixels(captured, t) }

// Three quarters of the interval, not the whole of it. The simulator composites
// at 60Hz with jitter, so spacing captures by a full 16.7ms made every callback
// that landed a little early wait for the next one: 60fps in, 50 out.
let minGap = UInt64(1_000_000_000 / max(1, maxFPS)) * 3 / 4

// onKeyRequest runs on encodeQueue after a keyframe is asked for. The
// simulator sets it to capture at once: a static screen composites nothing,
// and the keyframe would wait for the idle floor's next refresh.
var onKeyRequest: () -> Void = {}

// startControl reads stdin: EOF means stop; byte 17 asks for a keyframe; 0x80
// and a u32 sets the bitrate; 0x81 and a u16 sets the longest edge; 0x82 to 0x85
// drive the remote encoder (-remote): gate u8, keyframe, cap u32, longest edge u16. Parsed as a stream rather than scanned for 17,
// because the u32 can contain one.
func startControl() {
    signal(SIGPIPE, SIG_IGN)
    Thread.detachNewThread {
        var b = [UInt8](repeating: 0, count: 64)
        var q: [UInt8] = []
        while true {
            let n = read(0, &b, b.count)
            if n <= 0 { exit(0) }
            q += b[0..<n]
            while let op = q.first {
                if op == 17 {
                    q.removeFirst()
                    encodeQueue.async { mainEncoder.forceKey = true; onKeyRequest() }
                } else if op == 0x80 {
                    guard q.count >= 5 else { break }
                    let bps = q[1...4].reduce(0) { $0 << 8 | Int($1) }
                    q.removeFirst(5)
                    encodeQueue.async { mainEncoder.setBitRate(bps) }
                } else if op == 0x82 {
                    guard q.count >= 2 else { break }
                    let open = q[1] != 0
                    q.removeFirst(2)
                    encodeQueue.async { remoteEncoder?.setGate(open) }
                } else if op == 0x83 {
                    q.removeFirst()
                    encodeQueue.async { remoteEncoder?.forceKey = true; remoteEncoder?.wake() }
                } else if op == 0x84 {
                    guard q.count >= 5 else { break }
                    let bps = q[1...4].reduce(0) { $0 << 8 | Int($1) }
                    q.removeFirst(5)
                    encodeQueue.async { remoteEncoder?.setCap(bps) }
                } else if op == 0x85 {
                    guard q.count >= 3 else { break }
                    let px = Int(q[1]) << 8 | Int(q[2])
                    q.removeFirst(3)
                    encodeQueue.async { remoteEncoder?.setMaxSize(px) }
                } else if op == 0x81 {
                    guard q.count >= 3 else { break }
                    let px = Int(q[1]) << 8 | Int(q[2])
                    q.removeFirst(3)
                    encodeQueue.async { mainEncoder.setMaxSize(px) }
                } else {
                    q.removeFirst()
                }
            }
        }
    }
}
