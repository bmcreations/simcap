// What dump does with a SpringBoard notification banner, kept out of ax.swift
// so the tests build without the private frameworks it loads.
//
// A banner is not in the frontmost application's tree: SpringBoard draws it in
// its own process, over the app or the Home Screen, and a hit test at its
// centre reaches it. Measured on an iPhone 17 simulator, iOS 27.2, portrait,
// 402x874 points, with a push from `simctl push` while Settings was frontmost
// and again on the Home Screen:
//
//   - The hit lands in SpringBoard, an AXGenericElement with the identifier
//     NotificationShortLookView, label "NOTIFIER, now, <title>, <body>", frame
//     (8,58.7) 386x66, answering no accessibilityChildren.
//   - Its parent is an AXGroup labelled "Notification" with the same frame,
//     also childless and with no parent of its own, so the chain is two deep.
//   - Hits at x 12, 201 and 390 land in it from y 59 through y 124, so y 72
//     and y 104 both fall inside. The banner animates in: y 72 answered from
//     0.23 s after the push, y 104 from 0.35 s. It stayed about 7.4 s, and a
//     second push replaced it in place.
//   - On the Home Screen the dump already held that AXGroup as its last child,
//     frame and label only: the title and body were not in it.
//   - With no banner, the same two points hit Settings' own heading (in the
//     dump), and on the Home Screen an undumped SpringBoard AXGroup covering
//     the screen, 402x874, with no identifier.
//
// The two points are portrait measurements. Landscape is unmeasured: neither
// loupe's rotate nor `orient set` turned the simulator's screen.

// The identifier the banner's hit carries and a status bar item, the Dynamic
// Island, a cover sheet or an alert does not. The container's label,
// "Notification", is localised; this is not.
let bannerMarker = "NotificationShortLookView"

// Where dump looks for a banner without a hit to start from: the screen's
// middle, at these heights in points. Both fall inside the banner at its
// resting frame, and the first answers sooner while it slides in.
let bannerProbeHeights: [Double] = [72, 104]

// A banner is a short bar; anything taller than 40% of the screen is a sheet
// or the Home Screen's own group. 350 points of 874.
func bannerHeightLimit(screenHeight: Double) -> Double { screenHeight * 0.4 }

// How far up from the hit dump will climb: the measured chain is two deep.
let bannerClimbLimit = 4

// One element of the climb, as the values the decision needs.
struct BannerStep {
    var isApplication: Bool
    var inDump: Bool   // the walk from the frontmost application reached it
    var height: Double // points
}

enum BannerFind: Equatable {
    case none
    case new(up: Int)      // an element the dump lacks, `up` parents above the hit
    case existing(up: Int) // an element the dump already holds, `up` parents above
}

// findBanner decides whether a hit is a banner and which element is its
// container. Everything that rejects a hit is checked before parent(_:) is
// asked, since each parent is a request to the simulator and a screen with no
// banner reaches this once per probe.
//
// parent(n) is the element n+1 levels above the hit, nil past the top. The
// climb stops before an application element and before anything taller than
// limit. It also stops at an element the dump already holds: there the banner
// is that element, which the Home Screen's walk reaches on its own, and dump
// flags it rather than adding a second copy.
func findBanner(hit: BannerStep, inSpringBoard: Bool, id: String, limit: Double,
                parent: (Int) -> BannerStep?) -> BannerFind {
    guard inSpringBoard, !hit.inDump, id == bannerMarker, hit.height > 0, hit.height <= limit
    else { return .none }
    var up = 0
    while up < bannerClimbLimit, let p = parent(up) {
        if p.isApplication || p.height > limit { break }
        if p.inDump { return .existing(up: up + 1) }
        up += 1
    }
    return .new(up: up)
}

// bannerCovers reports whether an element's centre falls inside a banner's
// frame. Matches CGRect.contains: half-open on both axes, false for empty
// frames. A notification banner is an opaque overlay above the frontmost app,
// so any non-banner element whose centre sits inside it is occluded even if
// pass 1 hit-tested it before the banner finished sliding in.
func bannerCovers(midX: Double, midY: Double, x: Double, y: Double, width: Double, height: Double) -> Bool {
    guard width > 0, height > 0 else { return false }
    return midX >= x && midX < x + width && midY >= y && midY < y + height
}
