// scaledSize fits w x h inside maxSize on its longest edge, keeping the shape,
// with both sides a multiple of 8 as scrcpy's own encoder rounds them.
func scaledSize(_ w: Int, _ h: Int, _ maxSize: Int) -> (Int, Int) {
    let long = max(w, h)
    // The encoder crops an odd side to even, which left the SPS a pixel
    // short of the header on the Duo's 2853x2007 inner panel.
    let native = (w & ~1, h & ~1)
    guard maxSize > 0, long > maxSize else { return native }
    let f = Double(maxSize) / Double(long)
    func r8(_ v: Int) -> Int { max(8, Int((Double(v) * f / 8).rounded()) * 8) }
    // Rounding to 8 can land above the framebuffer (1206x2622 at 2620 gave
    // 1208x2624), which would upscale. A request that close to native is native.
    let (sw, sh) = (r8(w), r8(h))
    return sw > native.0 || sh > native.1 ? native : (sw, sh)
}

// resolveMaxSize is the longest edge an Encoder takes on from setMaxSize(px).
// 0 means the -maxsize flag's. The stdout encoder never goes above a flag that
// is set: the flag is its cap. The remote encoder's flag is only where it
// starts, and a viewer on a fast link asks for more, up to the framebuffer's own
// size, since scaledSize never scales a picture up.
// A negative px or flagMax counts as 0.
func resolveMaxSize(_ px: Int, flagMax: Int, remote: Bool) -> Int {
    let cap = max(0, flagMax)
    if px <= 0 { return cap }
    if remote || cap == 0 { return px }
    return min(px, cap)
}
