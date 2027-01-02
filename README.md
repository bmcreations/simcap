# simcap

The macOS helper [loupe](https://github.com/bmcreations/loupe) runs to stream
and drive iOS, tvOS and watchOS simulators and physical iPhones. Loupe starts it as a child
process and talks to it over stdin and stdout; it isn't meant to be run by
hand, though it can be.

simcap writes video in scrcpy's video wire format, so loupe reads an iOS
screen with the same parser it uses for an Android device. Frames are encoded
with VideoToolbox.

```
simcap <udid> [-bitrate bps] [-fps n]   stream a simulator
simcap <udid> -input                    inject a simulator's input
simcap <udid> -pasteboard               print a simulator's pasteboard on each change
simcap -hostpasteboard                  mirror this Mac's pasteboard
simcap -devices                         list physical iPhones and their HID capabilities
simcap <udid> -phone [name]             stream a physical iPhone on a cable
simcap <identifier> -phone-input        a physical iPhone's input
simcap <identifier> -phone-wifi [name]  stream a physical iPhone over Wi-Fi
simcap -caps                            print what this build can do
```

Each mode is documented at the top of its source file. loupe's
[docs/ios.md](https://github.com/bmcreations/loupe/blob/main/docs/ios.md)
covers how the server uses them.

## Apple TV and Apple Watch

In `-input` mode, Apple TV takes arrow keys, Return for Select, Escape for
Menu and `button playPause`. On Apple Watch, `button home` presses the
Digital Crown. Use `button crownUp` or `button crownDown` for a short turn.
The distance depends on the app. The Watch framebuffer is already upright,
so its display profile's rotation does not apply to video, screenshots or
touch coordinates.

## Private frameworks

| Frameworks | Loading | Used for |
| --- | --- | --- |
| `AVFoundation`, `CoreMediaIO` (macOS) | Standard link | `-phone` USB video, `-hostpasteboard` (no Xcode needed) |
| `CoreSimulator`, `SimulatorKit`, `AccessibilityPlatformTranslation`, `AVConference` | Runtime `dlopen` / `dlsym` | Simulator framebuffer, legacy HID, simulator AX, Wi-Fi receiver |
| `CoreDevice`, `CoreDeviceUtilities`, `CoreDeviceMediaStreamSupport` | `-weak_framework` (`coredevice/*.swift` stubs) | Phone listing/HID/AX, `-phone-wifi`, Xcode 27 simulator features (`COREDEVICE_27`) |

Private frameworks load from your own Xcode install; an Xcode update can break simcap until fixed here.

`bridge/` (`simcap-bridge`, Rust + `idevice`) reads a cabled iPhone's AX tree over its own CoreDevice tunnel, since `remoted` refuses `remoteAXService` to `CoreDeviceService`.

## Building

You need Xcode; the build uses `xcrun swiftc`.

Xcode 27 gives a build with everything. Built where an older CoreDevice is
installed (Xcode 26), simcap leaves out what needs Xcode 27's: a simulator's
input goes through SimulatorKit's legacy client, so two-finger gestures,
orientation and the hinge answer an error, the simulator pasteboard answers an
error and drops out of `-caps`, and the iPhone Duo's lit panel is not tracked.
The Makefile reads which CoreDevice is installed; `make simcap
COREDEVICE_27=0` builds the older form on any Mac.

```sh
make simcap               # writes .build/simcap, signed ad hoc
make simcap TEAM=<team>   # signs it with your Apple Development identity for that team
```

An ad hoc signature is enough for simulators. Streaming a phone needs camera
access, and macOS ties that grant to the signature, so an ad hoc build asks
again after every rebuild. Building with `TEAM` keeps the grant.

To use your build, copy `.build/simcap` to loupe's `.build/simcap`, or start
loupe with `-simcap <path>`. `release.sh` builds the signed, notarized zip
attached to loupe's releases.

## License

Apache 2.0. See [LICENSE](LICENSE).

iPhone, Mac, macOS and Xcode are trademarks of Apple Inc. simcap is not
affiliated with Apple.
