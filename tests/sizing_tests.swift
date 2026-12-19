import Foundation

@main
struct SizingTests {
    static var failures = 0
    static func check(_ ok: Bool, _ what: String) {
        if !ok { failures += 1; print("FAIL", what) }
    }

    static func main() {
        // setMaxSize on the remote encoder with -maxsize 1080 as its start.
        check(resolveMaxSize(0, flagMax: 1080, remote: true) == 1080, "0 returns to the flag's size")
        check(resolveMaxSize(1920, flagMax: 1080, remote: true) == 1920, "remote may exceed -maxsize")
        check(resolveMaxSize(720, flagMax: 1080, remote: true) == 720, "remote may go below -maxsize")
        check(resolveMaxSize(4096, flagMax: 0, remote: true) == 4096, "remote with no flag takes the request")

        // The stdout encoder keeps the flag as its cap.
        check(resolveMaxSize(1920, flagMax: 1080, remote: false) == 1080, "main is still capped by -maxsize")
        check(resolveMaxSize(720, flagMax: 1080, remote: false) == 720, "main may go below -maxsize")
        check(resolveMaxSize(1920, flagMax: 0, remote: false) == 1920, "main with no flag takes the request")
        check(resolveMaxSize(0, flagMax: 0, remote: false) == 0, "0 with no flag means native")

        // Negative inputs count as 0.
        check(resolveMaxSize(-5, flagMax: 1080, remote: true) == 1080, "negative request falls back to the flag (remote)")
        check(resolveMaxSize(-5, flagMax: 1080, remote: false) == 1080, "negative request falls back to the flag (main)")
        check(resolveMaxSize(-5, flagMax: 0, remote: true) == 0, "negative request with no flag is native")
        check(resolveMaxSize(1920, flagMax: -1, remote: false) == 1920, "negative flag is no flag (main)")
        check(resolveMaxSize(1920, flagMax: -1, remote: true) == 1920, "negative flag is no flag (remote)")
        check(resolveMaxSize(0, flagMax: -7, remote: true) == 0, "0 with a negative flag is native")
        check(resolveMaxSize(-5, flagMax: -7, remote: false) == 0, "both negative is native")

        // End to end through scaledSize on an iPhone 17 framebuffer, upright 1206x2622.
        let (fw, fh) = (1206, 2622)
        let atFlag = scaledSize(fw, fh, resolveMaxSize(0, flagMax: 1080, remote: true))
        check(atFlag.1 == 1080, "flag size sets a 1080 long edge, got \(atFlag)")
        let above = scaledSize(fw, fh, resolveMaxSize(1920, flagMax: 1080, remote: true))
        check(above.1 == 1920 && above.0 == 880, "remote at 1920 is 880x1920, got \(above)")
        let native = scaledSize(fw, fh, resolveMaxSize(4000, flagMax: 1080, remote: true))
        check(native == (1206, 2622), "a request above native stays native, got \(native)")
        let capped = scaledSize(fw, fh, resolveMaxSize(1920, flagMax: 1080, remote: false))
        check(capped.1 == 1080, "main stays at 1080, got \(capped)")

        // Rounding to 8 never takes a side above the framebuffer: a request just under
        // the long edge used to round 1206x2622 up to 1208x2624.
        check(scaledSize(1206, 2622, 2620) == (1206, 2622), "2620 on 1206x2622 stays native, got \(scaledSize(1206, 2622, 2620))")
        check(scaledSize(1206, 2622, 2621) == (1206, 2622), "2621 on 1206x2622 stays native")
        check(scaledSize(1206, 2622, 2622) == (1206, 2622), "native request stays native")
        check(scaledSize(1205, 2621, 0) == (1204, 2620), "odd sides are cropped to even")
        check(scaledSize(1206, 2622, -3) == (1206, 2622), "negative maxSize is native")
        var worst = 0
        for (w, h) in [(1206, 2622), (2853, 2007), (664, 1440), (1179, 2556), (1000, 1000), (9, 7)] {
            for m in 1...max(w, h) + 4 {
                let (sw, sh) = scaledSize(w, h, m)
                if sw > w || sh > h { worst += 1; print("FAIL scaledSize(\(w), \(h), \(m)) = \(sw)x\(sh) is above native") }
            }
        }
        check(worst == 0, "scaledSize never exceeds the framebuffer")
        check(scaledSize(1206, 2622, 1080).1 == 1080, "a real downscale still happens")

        print(failures == 0 ? "sizing: all passed" : "sizing: \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
