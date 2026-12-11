import Foundation

@main
struct BannerTests {
    static var failures = 0
    static func check(_ ok: Bool, _ what: String) {
        if !ok { failures += 1; print("FAIL", what) }
    }

    static let limit = bannerHeightLimit(screenHeight: 874)
    static let bar = BannerStep(isApplication: false, inDump: false, height: 66)

    // find runs findBanner with a chain of ancestors and says how many
    // parent requests it made.
    static func find(_ hit: BannerStep, springBoard: Bool = true, id: String = bannerMarker,
                     parents: [BannerStep]) -> (BannerFind, Int) {
        var asked = 0
        let r = findBanner(hit: hit, inSpringBoard: springBoard, id: id, limit: limit) { n in
            asked += 1
            return n < parents.count ? parents[n] : nil
        }
        return (r, asked)
    }

    static func main() {
        check(abs(limit - 349.6) < 0.001, "the height limit is 40% of the screen")

        // Over an app: the container is the Notification group above the hit,
        // and the chain ends there.
        let app = BannerStep(isApplication: false, inDump: false, height: 66)
        check(find(bar, parents: [app]).0 == .new(up: 1), "a banner over an app is the group above its hit")

        // The climb stops before an application element.
        let application = BannerStep(isApplication: true, inDump: false, height: 66)
        check(find(bar, parents: [application]).0 == .new(up: 0), "a SpringBoard hit under an application parent is its own container")
        check(find(bar, parents: [app, application]).0 == .new(up: 1), "the climb stops before an application element")

        // The Home Screen's walk already holds the group.
        let held = BannerStep(isApplication: false, inDump: true, height: 66)
        check(find(bar, parents: [held]).0 == .existing(up: 1), "a banner whose container is in the dump flags that element")
        check(find(bar, parents: [app, held]).0 == .existing(up: 2), "an in-dump ancestor above a new one is the container")
        let heldApp = BannerStep(isApplication: true, inDump: true, height: 66)
        check(find(bar, parents: [heldApp]).0 == .new(up: 0), "an in-dump application element is never the container")
        let heldTall = BannerStep(isApplication: false, inDump: true, height: 874)
        check(find(bar, parents: [heldTall]).0 == .new(up: 0), "an in-dump parent taller than a banner is never the container")

        // A hit the dump already holds is an app element, not a banner.
        let dumped = BannerStep(isApplication: false, inDump: true, height: 66)
        let r1 = find(dumped, parents: [app])
        check(r1.0 == .none && r1.1 == 0, "a hit already in the dump is rejected with no climb")

        // An edit menu or a web page answers from the app's own process.
        let r2 = find(bar, springBoard: false, parents: [app])
        check(r2.0 == .none && r2.1 == 0, "a hit outside SpringBoard is rejected with no climb")

        // The Home Screen with no banner: SpringBoard's screen-sized group.
        let screen = BannerStep(isApplication: false, inDump: false, height: 874)
        let r3 = find(screen, id: "", parents: [app])
        check(r3.0 == .none && r3.1 == 0, "a full-height cover sheet is rejected with no climb")
        let r4 = find(screen, parents: [app])
        check(r4.0 == .none && r4.1 == 0, "a full-height hit is rejected even with the banner's identifier")
        let flat = BannerStep(isApplication: false, inDump: false, height: 0)
        check(find(flat, parents: []).0 == .none, "a hit with no frame is rejected")

        // A small SpringBoard element without the identifier: a status bar item.
        let r5 = find(bar, id: "", parents: [app])
        check(r5.0 == .none && r5.1 == 0, "a small SpringBoard hit without the banner's identifier is rejected with no climb")
        check(find(bar, id: "Dynamic Island", parents: [app]).0 == .none, "another identifier is rejected")

        // No parent at all, and a parent too tall to be part of a banner.
        check(find(bar, parents: []).0 == .new(up: 0), "a parentless hit is its own container")
        let tall = BannerStep(isApplication: false, inDump: false, height: 874)
        check(find(bar, parents: [tall]).0 == .new(up: 0), "the climb stops before an element taller than the limit")
        check(find(bar, parents: [app, tall]).0 == .new(up: 1), "the climb keeps what it passed before a tall element")
        let edge = BannerStep(isApplication: false, inDump: false, height: limit)
        check(find(bar, parents: [edge]).0 == .new(up: 1), "an ancestor exactly at the limit is kept")

        // A runaway chain is cut.
        let endless = Array(repeating: app, count: 20)
        let r6 = find(bar, parents: endless)
        check(r6.0 == .new(up: bannerClimbLimit) && r6.1 == bannerClimbLimit, "the climb is capped")

        // Geometric occlusion against the banner's resting frame (8, 58.67, 386, 66).
        check(bannerCovers(midX: 201, midY: 91.67, x: 8, y: 58.67, width: 386, height: 66), "centre inside banner is covered")
        check(bannerCovers(midX: 8, midY: 58.67, x: 8, y: 58.67, width: 386, height: 66), "top-left edge is inclusive")
        check(!bannerCovers(midX: 394, midY: 91.67, x: 8, y: 58.67, width: 386, height: 66), "right edge is exclusive")
        check(!bannerCovers(midX: 201, midY: 124.67, x: 8, y: 58.67, width: 386, height: 66), "bottom edge is exclusive")
        check(!bannerCovers(midX: 201, midY: 437, x: 8, y: 58.67, width: 386, height: 66), "centre below banner is not covered")
        check(!bannerCovers(midX: 201, midY: 91.67, x: 8, y: 58.67, width: 0, height: 66), "empty width covers nothing")
        check(!bannerCovers(midX: 201, midY: 91.67, x: 8, y: 58.67, width: 386, height: 0), "empty height covers nothing")

        print(failures == 0 ? "banner: all passed" : "banner: \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
