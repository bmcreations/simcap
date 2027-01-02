// Declarations only, matching the mangled names CoreDevice.framework exports
// on Xcode 27. Compiled into a .swiftmodule and never linked: simcap
// links the real framework. What is inside `#if COREDEVICE_27` first ships
// with Xcode 27; the Makefile sets it from the installed framework.
import AppKit
import CoreDeviceUtilities
import Foundation

public enum HIDButtonState: UInt8 { case up, down }

public struct Capability {}

public protocol DeviceCapabilityProtocol {}

public protocol HIDButton: DeviceCapabilityProtocol {
  func sendCustomButton(usagePage: Int, usageCode: Int, state: HIDButtonState) throws
  func sendBarrier()
}

public protocol DeviceCapability {
  associatedtype ProtocolType
  associatedtype ImplType
}

public struct HIDDeviceCapability: DeviceCapability {
  public typealias ProtocolType = Any
  public typealias ImplType = Any
}
public struct ButtonHIDCapability: DeviceCapability {
  public typealias ProtocolType = Any
  public typealias ImplType = Any
}

public struct CapabilityStaticMember<A> {}
extension CapabilityStaticMember where A == HIDDeviceCapability {
  public static var button: CapabilityStaticMember<ButtonHIDCapability> { fatalError() }
}

open class RemoteDevice {
  open var deviceIdentifier: UUID { get { fatalError() } set {} }
  // Answered by the phone itself, so it is also a round trip to it.
  open var currentLockState: LockState { get async throws { fatalError() } }
  // Holds the tunnel open while the assertion lives. Without one,
  // CoreDeviceService lets the tunnel go about 15s after its last user and
  // remotepairingd cancels it: 'No active usage assertions'.
  public final func acquireDeviceUsageAssertion(withReason: String, options: UsageAssertionOptions) async throws -> DeviceUsageAssertion { fatalError() }
  open func getImplementation<A: DeviceCapability>(for: CapabilityStaticMember<A>) async throws -> A.ProtocolType { fatalError() }
}

open class DeviceUsageAssertion {}

public struct UsageAssertionOptions {
  public init(requiredPreparedness: DevicePreparedness) { fatalError() }
}

public struct DevicePreparedness {
  public init(rawValue: Int) { fatalError() }
  public static var powerAssertionTaken: DevicePreparedness { fatalError() }
}

public struct LockState {
  public var hasBeenUnlockedSinceBoot: Bool { fatalError() }
  public var isPasscodeRequired: Bool { fatalError() }
}

public protocol CoreDeviceServiceConnection {}
public struct CoreDeviceService {
  public static var sharedConnection: any CoreDeviceServiceConnection { fatalError() }
}
public enum DeviceVisibilityClass: String, Hashable, CaseIterable {
  case `default`
#if COREDEVICE_27
  case simulators
#endif
  case devicesBeingProvisioned, wirelessPairableDevices
}

open class DeviceManager {
  public init(serviceConnection: any CoreDeviceServiceConnection, allowedDeviceVisibilityClasses: Set<DeviceVisibilityClass>) { fatalError() }
  open func awaitFullInitialization() async {}
  public static var shared: DeviceManager { fatalError() }
  public final func allDevices() -> [RemoteDevice] { fatalError() }
#if COREDEVICE_27
  open func waitForPostPluginLoadCheckIn() async {}
#endif
}

// Exported by CoreDeviceUtilities under the CoreDevice module name.
public struct HIDKeyboardUsageCode {
  public init(rawValue: UInt16) { fatalError() }
}
public protocol HIDKeyboard: DeviceCapabilityProtocol {
  func send(key: HIDKeyboardUsageCode, state: HIDButtonState) throws
  func sendBarrier()
}
public struct KeyboardHIDCapability: DeviceCapability {
  public typealias ProtocolType = Any
  public typealias ImplType = Any
}
extension CapabilityStaticMember where A == HIDDeviceCapability {
  public static var keyboard: CapabilityStaticMember<KeyboardHIDCapability> { fatalError() }
}

// The touch digitizer, served by dtuhidd beside the button and keyboard.
public enum DigitizerEventType { case start, position, end }
public enum DigitizerEdge { case none, top, bottom, left, right }
public enum DigitizerTarget {
  case mainScreen
#if COREDEVICE_27
  case display1, display2, display3, display4, display5, display6, display7, display8, display9, display10
#endif
}
public struct DigitizerPoint {
  public init(x: Double, y: Double) { fatalError() }
}
public protocol HIDDigitizer: DeviceCapabilityProtocol {
  func send(pointOne: DigitizerPoint, pointTwo: DigitizerPoint?, eventType: DigitizerEventType, edge: DigitizerEdge, target: DigitizerTarget) throws
  func sendBarrier()
}
public struct DigitizerHIDCapability: DeviceCapability {
  public typealias ProtocolType = Any
  public typealias ImplType = Any
}
extension CapabilityStaticMember where A == HIDDeviceCapability {
  public static var digitizer: CapabilityStaticMember<DigitizerHIDCapability> { fatalError() }
}

// The pasteboard, which Device Hub syncs through. The snapshot types live in
// CoreDeviceUtilities and are mangled under that module; the error lives
// there too and is mangled under this one, so each names where its symbols
// say it was defined.
@available(macOS 10.10, *)
@_originallyDefinedIn(module: "CoreDevice", macOS 10.10)
public struct CoreDeviceError: Error {}

#if COREDEVICE_27
@available(macOS 10.10, *)
@_originallyDefinedIn(module: "CoreDeviceUtilities", macOS 10.10)
public enum PasteboardDataInclusionPolicy {
  case allPromised, allResolved, matchSource, promiseSecondary
  case thresholdData(Int64)
}

@available(macOS 10.10, *)
@_originallyDefinedIn(module: "CoreDeviceUtilities", macOS 10.10)
public struct PasteboardSnapshot {
  public init(from: NSPasteboard, dataPolicy: PasteboardDataInclusionPolicy) throws(CoreDeviceError) { fatalError() }
  public func write(to: NSPasteboard) throws(CoreDeviceError) -> Int { fatalError() }
  public var containsConfidentialContent: Bool { fatalError() }
}

public final class PasteboardMonitorSession {
  public var snapshotStream: AsyncThrowingStream<PasteboardSnapshot, Error> { fatalError() }
  public func invalidate() {}
}

public protocol PasteboardProtocol: DeviceCapabilityProtocol {
  func currentPasteboardSnapshot(pasteboardName: String, dataPolicy: PasteboardDataInclusionPolicy) async throws(CoreDeviceError) -> PasteboardSnapshot
  func monitorPasteboardChanges(pasteboardName: String, dataPolicy: PasteboardDataInclusionPolicy, includeInitialState: Bool) async throws(CoreDeviceError) -> PasteboardMonitorSession
  func setPasteboardContents(pasteboardName: String, pasteboardSnapshot: PasteboardSnapshot) async throws(CoreDeviceError) -> PasteboardSnapshot
}
public struct PasteboardCapability: DeviceCapability {
  public typealias ProtocolType = Any
  public typealias ImplType = Any
}
extension CapabilityStaticMember where A: DeviceCapability {
  public static var pasteboard: CapabilityStaticMember<PasteboardCapability> { fatalError() }
}
#endif

// The device's displays, which say which panel is lit: on the iPhone Duo both
// framebuffers stay allocated and only one is drawn. Exported by
// CoreDeviceUtilities under this module's name, like the keyboard types.
public struct Display {
  public enum BacklightState {
    case unknown, off, activeOn, activeDimmed, inactiveOn
    public var rawValue: String { fatalError() }
  }
#if COREDEVICE_27
  public var active: Bool? { fatalError() }
  public var backlightState: BacklightState { fatalError() }
#endif
  public var external: Bool { fatalError() }
  public var displayId: UInt32 { fatalError() }
  public var name: String { fatalError() }
  public var nativeSize: CGSize { fatalError() }
  public var chromeIdentifier: String? { fatalError() }
}
public struct DisplayInfo {
  public var displays: [Display] { fatalError() }
}
extension RemoteDevice {
  public var displayInfo: DisplayInfo { get async throws { fatalError() } }
}

#if COREDEVICE_27
// Vendor-defined HID reports. Device Hub's hinge slider sends the fold angle
// this way, page 0xff61 usage 0x5b.
public protocol HIDVendorDefined: DeviceCapabilityProtocol {
  func send(usagePage: UInt16, usage: UInt16, version: UInt32, data: Data) throws(CoreDeviceError)
  func sendBarrier()
}
public struct VendorDefinedHIDCapability: DeviceCapability {
  public typealias ProtocolType = Any
  public typealias ImplType = Any
}
extension CapabilityStaticMember where A == HIDDeviceCapability {
  public static var vendorDefined: CapabilityStaticMember<VendorDefinedHIDCapability> { fatalError() }
}
#endif

// A socket to a service on the device by its RemoteServiceDiscovery name,
// through the CoreDevice tunnel. Xcode's Device Hub opens the phone's
// accessibility service this way.
public protocol CreateServiceSocketProtocol: DeviceCapabilityProtocol {
  func fileHandle(toServiceNamed: String) async throws -> FileHandle
}
public struct CreateServiceSocketCapability: DeviceCapability {
  public typealias ProtocolType = Any
  public typealias ImplType = Any
}

// Orientation control, which Device Hub's rotate buttons use. The enums and
// OrientationInfo are exported by CoreDeviceUtilities under this module's
// name, like the keyboard types.
public enum DeviceOrientation: String, CaseIterable {
  case unknown, portrait, portraitUpsideDown, landscapeLeft, landscapeRight, faceUp, faceDown
}

public enum DeviceOrientationRotationDirection: String {
  case left, right
}

public struct OrientationInfo: CustomStringConvertible {
  public var currentDeviceOrientation: DeviceOrientation { fatalError() }
  public var currentDeviceNonFlatOrientation: DeviceOrientation { fatalError() }
  public var currentDeviceOrientationLocked: Bool { fatalError() }
  public var description: String { fatalError() }
}

public protocol OrientationControl: DeviceCapabilityProtocol {
  func changeDeviceOrientation(_ orientation: DeviceOrientation) async throws -> OrientationInfo
  func currentDeviceOrientation() async throws -> OrientationInfo
  func rotate(direction: DeviceOrientationRotationDirection) async throws -> OrientationInfo
}
public struct OrientationControlCapability: DeviceCapability {
  public typealias ProtocolType = Any
  public typealias ImplType = Any
}
extension CapabilityStaticMember where A: DeviceCapability {
  public static var createServiceSocket: CapabilityStaticMember<CreateServiceSocketCapability> { fatalError() }
  public static var orientationControl: CapabilityStaticMember<OrientationControlCapability> { fatalError() }
}

#if COREDEVICE_27
// The hinge's angle as the device reads it, which is what Device Hub's hinge
// readout shows: a write sets where the hinge goes, and this says where it is.
public struct DeviceMotionManager {
  public var supportsHingeAngle: Bool { fatalError() }
  public func monitorHingeAngle(config: HingeAngleStreamConfig) async throws(CoreDeviceError) -> AsyncThrowingStream<[DeviceHingeAngleSnapshot], Error> { fatalError() }
}
public protocol MonitorMotionProtocol: DeviceCapabilityProtocol {
  func motionManager() async throws(CoreDeviceError) -> DeviceMotionManager
}
public struct MonitorMotionCapability: DeviceCapability {
  public typealias ProtocolType = Any
  public typealias ImplType = Any
}
extension CapabilityStaticMember where A: DeviceCapability {
  public static var monitorMotion: CapabilityStaticMember<MonitorMotionCapability> { fatalError() }
}

// Screenshot capture on physical iOS devices through CoreDevice's own
// capability (the same path `devicectl device capture screenshot` uses).
public protocol CaptureScreenshotProtocol: DeviceCapabilityProtocol {
  func captureScreenshot(displayUniqueID: String?, format: ScreenshotImageFormat) async throws(CoreDeviceError) -> CaptureScreenshotOutput
}
public struct CaptureScreenshotCapability: DeviceCapability {
  public typealias ProtocolType = Any
  public typealias ImplType = Any
}
extension CapabilityStaticMember where A: DeviceCapability {
  public static var captureScreenshot: CapabilityStaticMember<CaptureScreenshotCapability> { fatalError() }
}
#endif
