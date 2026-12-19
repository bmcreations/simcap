import Foundation

@main
struct BudgetTests {
    static var failures = 0
    static func check(_ ok: Bool, _ what: String) {
        if !ok { failures += 1; print("FAIL", what) }
    }

    static func main() {
        let ms: UInt64 = 1_000_000
        // 2 Mbps with 50 ms of credit: 12,500 bytes.
        var b = RateBudget(rateBps: 2_000_000, depthMs: 50, now: 0)
        check(b.allow(0), "starts with credit")
        b.spend(40_000, now: 0) // a 40 KB scroll frame: 27,500 bytes of debt
        check(!b.allow(16 * ms), "skips while in debt")
        check(abs(Double(b.untilClear()) / 1e6 - 94) < 2, "debt clears in about 94 ms, got \(Double(b.untilClear()) / 1e6)")
        check(!b.allow(100 * ms), "still in debt at 100 ms")
        check(b.allow(111 * ms), "clear by 111 ms")
        check(b.allow(10_000 * ms) && b.tokens <= 12_500, "credit never above the depth")

        // A burst like the bench's 2 Mbps runs (3 KB frames, then 15-45 KB as a
        // scroll lands) fed through the budget into a 2 Mbps link: queueing stays
        // within the depth plus the largest single frame's link time.
        let burst = [3000, 3000, 45000, 30000, 15000, 15000, 3000, 40000, 20000, 3000, 3000, 3000]
        var link = 0.0, worst = 0.0, sent = 0
        var bb = RateBudget(rateBps: 2_000_000, depthMs: 50, now: 0)
        for i in 0..<240 {
            let now = UInt64(i) * 16_667_000
            guard bb.allow(now) else { continue }
            let bytes = burst[i % burst.count]
            bb.spend(bytes, now: now)
            let t = Double(now) / 1e9
            link = max(link, t) + Double(bytes) * 8 / 2_000_000
            worst = max(worst, link - t)
            sent += 1
        }
        check(worst < 0.050 + 0.180 + 0.01, "queue \(Int(worst * 1000)) ms within 50 ms depth + one 45 KB frame")
        // The burst averages 15 KB a frame, 7 Mbps at 60 fps; 2 Mbps carries about 65 of them in 4 s.
        check(sent >= 50, "still sends \(sent) of 240")

        var unbudgeted = 0.0, worstOff = 0.0
        for i in 0..<240 {
            let t = Double(i) / 60
            unbudgeted = max(unbudgeted, t) + Double(burst[i % burst.count]) * 8 / 2_000_000
            worstOff = max(worstOff, unbudgeted - t)
        }
        check(worstOff > 1.0, "without the budget the same burst queues past 1 s (\(Int(worstOff * 1000)) ms)")

        // Off: always allows, never in debt.
        var off = RateBudget(rateBps: 2_000_000, depthMs: 0, now: 0)
        off.spend(1_000_000, now: 0)
        check(off.allow(0), "depth 0 turns the budget off")

        // A lower cap drops credit above the new depth.
        var r = RateBudget(rateBps: 4_000_000, depthMs: 50, now: 0)
        r.setRate(1_000_000, now: 0)
        check(r.tokens <= 6_250, "setRate trims credit to the new depth")

        // QualitySteer against a model of the offline sizes: a delta frame grows
        // about 19x from Quality 0.3 to 0.6 (busy scroll 6 KB -> 115 KB).
        func size(_ q: Double, at06: Double) -> Int { Int(at06 * exp(9.8 * (q - 0.6))) }
        let frame = 16_667_000 as UInt64
        var st = QualitySteer(rateBps: 2_000_000, maxQ: 0.6)
        check(abs(st.target - 8333) < 1, "2 Mbps at 30 fps aims for 8,333 B, got \(st.target)")
        var now: UInt64 = 0
        for _ in 0..<10 { st.observe(size(st.q, at06: 115_000), now: now); now += frame }
        check(Double(size(st.q, at06: 115_000)) <= 1.5 * st.target, "busy scroll held near the target within 10 frames, q \(st.q)")
        var biggest = 0
        for _ in 0..<120 { let b = size(st.q, at06: 115_000); biggest = max(biggest, b); st.observe(b, now: now); now += frame }
        check(Double(biggest) <= 1.5 * st.target, "settled busy frames stay under 1.5x target, biggest \(biggest)")

        // Light live content. The size model alone falls to a few bytes at a low q,
        // which is what a still frame looks like; a live frame never does, since
        // it always carries its change, so the model is floored at 600 B, over
        // the still threshold (an earlier version of this test used a heavier
        // model, 20 KB at q 0.6, to dodge the recovery path instead).
        func live(_ q: Double, at06: Double) -> Int { max(600, size(q, at06: at06)) }
        let busyQ = st.q
        for _ in 0..<60 { st.observe(live(st.q, at06: 1_000), now: now); now += frame } // 1 s of light content
        check(st.q <= busyQ * pow(1.03, 10) + 1e-9, "raises at most 3% per 100 ms, \(busyQ) -> \(st.q)")
        check(st.q > busyQ, "raises while frames are well under the target")

        var light = QualitySteer(rateBps: 2_000_000, maxQ: 0.6)
        for i in 0..<120 { light.observe(size(light.q, at06: 3_000), now: UInt64(i) * frame) }
        check(light.q == 0.6, "light content keeps the top quality, got \(light.q)")

        // Still-screen recovery. Scroll until q is cut, then the picture stops.
        var still = QualitySteer(rateBps: 2_000_000, maxQ: 0.8)
        var tn: UInt64 = 0
        for _ in 0..<60 { still.observe(size(still.q, at06: 115_000), now: tn); tn += frame }
        let cut = still.q
        check(cut < 0.5, "busy scroll cut q well below the top, got \(cut)")
        // Unchanged-picture frames at 60 fps: back at maxQ within 300 ms (plus a frame).
        var settled: UInt64 = 0
        for i in 0..<30 {
            still.observe(250, now: tn)
            if still.q == 0.8 { settled = UInt64(i) * frame; break }
            tn += frame
        }
        check(still.q == 0.8, "still frames restore maxQ, got \(still.q)")
        check(settled <= 300_000_000 + frame, "restored within 300 ms, took \(settled / 1_000_000) ms")

        // The idle floor alone: one tiny frame after a 250 ms gap restores maxQ.
        var floorOnly = QualitySteer(rateBps: 2_000_000, maxQ: 0.8)
        floorOnly.observe(100_000, now: 1_000 * ms)
        check(floorOnly.q < 0.8, "a big frame cuts q")
        floorOnly.observe(250, now: 1_250 * ms)
        check(floorOnly.q == 0.8, "an idle-floor frame restores maxQ at once, got \(floorOnly.q)")

        // Light but live frames do not trip the recovery: 1.5 KB frames at 60 fps are
        // over the still threshold, so q keeps its 3% steps.
        var liveSteer = QualitySteer(rateBps: 2_000_000, maxQ: 0.8)
        for i in 0..<10 { liveSteer.observe(100_000, now: UInt64(i) * frame) }
        let liveQ = liveSteer.q
        for i in 0..<30 { liveSteer.observe(1_500, now: 1_000 * ms + UInt64(i) * frame) } // 500 ms
        check(liveSteer.q < 0.8, "light live frames do not jump to maxQ, got \(liveSteer.q) from \(liveQ)")

        // The still threshold stays in a 300-400 B band whatever the cap, so it does
        // not grow into live frames at a high one.
        for (bps, want) in [(500_000, 300.0), (2_000_000, 400.0), (8_000_000, 400.0), (50_000_000, 400.0)] {
            let s = QualitySteer(rateBps: bps, maxQ: 0.8)
            check(s.stillBytes == want, "still threshold at \(bps) bps is \(want) B, got \(s.stillBytes)")
        }
        // 8 Mbps: 1.5 KB live frames (5% of the 33 KB target is 1,667 B, which the
        // old rule counted as still) must not restore, for a run or after a gap.
        var fast = QualitySteer(rateBps: 8_000_000, maxQ: 0.8)
        for i in 0..<10 { fast.observe(400_000, now: UInt64(i) * frame) }
        let fastQ = fast.q
        var fastRestored = false
        for i in 0..<60 { fastRestored = fast.observe(1_500, now: 1_000 * ms + UInt64(i) * frame) || fastRestored }
        check(!fastRestored && fast.q < 0.8, "1.5 KB live frames at 8 Mbps do not restore, q \(fastQ) -> \(fast.q)")
        fast.observe(1_500, now: 3_000 * ms) // 2 s after the run: a gap, but not a still frame
        check(fast.q < 0.8, "a 1.5 KB frame after a gap at 8 Mbps is not an idle-floor frame, got \(fast.q)")
        // A real still frame still restores there.
        var fastStill = QualitySteer(rateBps: 8_000_000, maxQ: 0.8)
        fastStill.observe(400_000, now: 0)
        check(fastStill.observe(250, now: 250 * ms) && fastStill.q == 0.8, "an idle-floor frame restores at 8 Mbps")
        // And at a low cap, where 5% of the target is under a skip frame's size.
        var slow = QualitySteer(rateBps: 500_000, maxQ: 0.8)
        slow.observe(50_000, now: 0)
        check(slow.observe(250, now: 250 * ms) && slow.q == 0.8, "an idle-floor frame restores at 500 kbps")

        // Oscillation: with q depressed to 0.2 at 2 Mbps, small live frames (a
        // cursor, a spinner) of 410-600 B sat under the old 417 B threshold. One
        // of them after a 250 ms gap, or a 300 ms run, jumped q to 0.8, the next
        // frame cost 140 KB, the cut took q back down, and it repeated. They
        // are over the threshold now and q only climbs by its 3% steps.
        var osc = QualitySteer(rateBps: 2_000_000, maxQ: 0.8)
        var ot: UInt64 = 0
        for _ in 0..<2 { osc.observe(100_000, now: ot); ot += frame } // 0.8 -> 0.4 -> 0.2
        check(abs(osc.q - 0.2) < 1e-9, "q depressed to 0.2, got \(osc.q)")
        var jumps = 0, peak = 0.0
        for i in 0..<240 { // 4 s of 410 B frames: 60 fps in bursts, then 250 ms gaps
            ot += i % 30 == 0 ? 250 * ms : frame
            if osc.observe(410, now: ot) { jumps += 1 }
            peak = max(peak, osc.q)
        }
        check(jumps == 0, "small live frames at a depressed q never restore maxQ, jumped \(jumps)x")
        check(peak <= 0.2 * pow(1.03, 45), "q only climbs by 3% steps, peak \(peak)")
        // The jump is reported once, for the frame that made it.
        var once = QualitySteer(rateBps: 2_000_000, maxQ: 0.8)
        once.observe(100_000, now: 0)
        check(once.q < 0.8, "q was cut")
        check(once.observe(250, now: 250 * ms), "the restoring frame reports the jump")
        check(!once.observe(250, now: 266 * ms) && !once.observe(250, now: 700 * ms), "frames at maxQ report none")
        var steady = QualitySteer(rateBps: 2_000_000, maxQ: 0.8)
        check(!steady.observe(250, now: 0) && !steady.observe(250, now: 400 * ms), "still frames at maxQ from the start report none")

        // Times that run backwards or start at 0 do not trap or restore.
        var odd = QualitySteer(rateBps: 2_000_000, maxQ: 0.8)
        odd.observe(100_000, now: 5_000 * ms)
        odd.observe(250, now: 1_000 * ms) // earlier than the last frame
        odd.observe(250, now: 0)
        check(odd.q < 0.8, "frames out of order do not restore, got \(odd.q)")
        var zero = QualitySteer(rateBps: 2_000_000, maxQ: 0.8)
        zero.observe(100_000, now: 0)
        check(zero.observe(250, now: 250 * ms), "a first frame at time 0 still counts as the previous one")

        // A medium frame in the middle resets the run.
        var broken = QualitySteer(rateBps: 2_000_000, maxQ: 0.8)
        broken.observe(100_000, now: 0)
        for i in 1..<15 { broken.observe(250, now: UInt64(i) * frame) } // 233 ms
        broken.observe(2_000, now: 15 * frame)
        for i in 16..<30 { broken.observe(250, now: UInt64(i) * frame) } // a fresh 233 ms
        check(broken.q < 0.8, "a non-still frame restarts the 300 ms run, got \(broken.q)")

        // A higher default quality still sits behind the budget: at maxQ 0.8 a busy
        // scroll (model: 816 KB a frame at the top) is capped by RateBudget to the
        // link, whatever the steer allows.
        var steer80 = QualitySteer(rateBps: 2_000_000, maxQ: 0.8)
        var bud = RateBudget(rateBps: 2_000_000, depthMs: 50, now: 0)
        var sentBytes = 0, sentFrames = 0, lastBytes = 0, firstBytes = 0
        for i in 0..<600 { // 10 s at 60 fps
            let at = UInt64(i) * frame
            guard bud.allow(at) else { continue }
            let bytes = size(steer80.q, at06: 115_000)
            bud.spend(bytes, now: at)
            steer80.observe(bytes, now: at)
            if sentFrames == 0 { firstBytes = bytes }
            sentBytes += bytes
            sentFrames += 1
            lastBytes = bytes
        }
        // A frame is allowed whenever the bucket is not in debt, so everything sent
        // before the last frame fits in the opening credit plus what the link
        // carries; only the last frame may overshoot, by its own size.
        let linkBytes = 2_000_000 / 8 * 10
        let depthBytes = 12_500
        check(sentBytes <= linkBytes + depthBytes + lastBytes,
              "budget holds a busy scroll at maxQ 0.8 to the cap plus the last frame: sent \(sentBytes) of \(linkBytes), last \(lastBytes)")
        check(firstBytes > 500_000, "the first frame is the one at maxQ, \(firstBytes) B")
        // And it uses the link: the 816 KB first frame is 2.6 s of debt, and q settles
        // after that, so the rest of the 10 s is carried near the cap.
        check(sentBytes >= linkBytes * 9 / 10 && sentFrames >= 100,
              "a busy scroll still fills the link: sent \(sentBytes) of \(linkBytes) in \(sentFrames) frames")

        var floor = QualitySteer(rateBps: 500_000, maxQ: 0.6)
        for i in 0..<60 { floor.observe(500_000, now: UInt64(i) * frame) }
        check(floor.q == 0.1, "never below the floor, got \(floor.q)")

        var cap = QualitySteer(rateBps: 2_000_000, maxQ: 0.6)
        cap.setRate(4_000_000)
        check(abs(cap.target - 16_667) < 1, "a higher cap raises the target, got \(cap.target)")

        print(failures == 0 ? "budget: all passed" : "budget: \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
