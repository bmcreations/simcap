import Foundation

@main
struct IdleTests {
    static var failures = 0
    static func check(_ ok: Bool, _ what: String) {
        if !ok { failures += 1; print("FAIL", what) }
    }

    static let ms: UInt64 = 1_000_000
    static let tick = 250 * ms
    static let a = IdleShot(id: 40, seed: 249, turn: 0)

    static func act(_ sinceEncode: UInt64, sinceKey: UInt64 = 2_000 * ms, keyPending: Bool = false, fast: Bool = false,
                    last: IdleShot? = a, now: IdleShot? = a) -> IdleAction {
        idleAction(sinceEncode: sinceEncode, sinceKey: sinceKey, tick: tick, floor: 250 * ms, refresh: 1_000 * ms,
                   keyInterval: 5_000 * ms, keyPending: keyPending, fast: fast, last: last, now: now)
    }

    static func main() {
        check(act(200 * ms) == .skip, "nothing before the floor")
        check(act(200 * ms, now: IdleShot(id: 40, seed: 250, turn: 0)) == .skip, "a change still waits for the floor")
        check(act(10_000 * ms, last: nil) == .encode, "the first tick encodes")
        check(act(10_000 * ms, now: nil) == .encode, "no surface to compare: encode as before")

        // The fix: an unchanged screen is not re-encoded at the floor.
        check(act(248 * ms) == .skip, "unchanged at 250ms: skip")
        check(act(498 * ms) == .skip, "unchanged at 500ms: skip")
        check(act(748 * ms) == .skip, "unchanged at 750ms: skip")
        check(act(998 * ms) == .encode, "unchanged at the fourth tick: refresh")

        check(act(250 * ms, now: IdleShot(id: 40, seed: 250, turn: 0)) == .encode, "a new seed encodes at the floor")
        check(act(250 * ms, now: IdleShot(id: 41, seed: 249, turn: 0)) == .encode, "another surface encodes")
        check(act(250 * ms, now: IdleShot(id: 40, seed: 249, turn: 90)) == .encode, "a turn encodes")
        check(act(250 * ms, keyPending: true) == .encode, "a pending keyframe encodes")
        check(act(250 * ms, fast: true) == .encode, "a lighting panel encodes every floor")

        check(act(250 * ms, sinceKey: 4_998 * ms) == .key, "a due keyframe is forced")
        check(act(250 * ms, sinceKey: 4_800 * ms) == .skip, "not due 200ms early")

        // A minute of a static screen at the 250ms tick, the encoder stamping
        // each frame 2ms after its tick and its keyframe 5ms after: about one
        // frame a second, a keyframe within a tick of every 5 seconds.
        var lastEncode: UInt64 = 0, lastKey: UInt64 = 0, last: IdleShot? = nil
        var frames = 0, keys = 0, worstKeyGap: UInt64 = 0
        var t: UInt64 = 0
        var first = true
        while t < 60_000 * ms {
            let action = idleAction(sinceEncode: first ? .max : t - lastEncode, sinceKey: first ? .max : t - lastKey,
                                    tick: tick, floor: 250 * ms, refresh: 1_000 * ms, keyInterval: 5_000 * ms,
                                    keyPending: first, fast: false, last: last, now: a)
            if action != .skip {
                frames += 1
                lastEncode = t + 2 * ms
                last = a
                if action == .key || first {
                    keys += 1
                    if !first { worstKeyGap = max(worstKeyGap, t + 5 * ms - lastKey) }
                    lastKey = t + 5 * ms
                }
                first = false
            }
            t += tick
        }
        check(frames >= 59 && frames <= 61, "about 60 frames in a static minute, got \(frames)")
        check(keys >= 12 && keys <= 13, "a keyframe every 5s, got \(keys)")
        check(worstKeyGap <= 5_000 * ms + tick, "no keyframe more than a tick late, worst \(worstKeyGap / ms)ms")

        if failures > 0 { print("\(failures) failed"); exit(1) }
        print("idle: ok")
    }
}
