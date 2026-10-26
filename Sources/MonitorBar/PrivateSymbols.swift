import Foundation
import IOKit

// Loads private Apple symbols at runtime via dlsym so we don't need to link
// private frameworks at build time. Opaque handles are kept as raw pointers.
enum PrivateSymbols {
    static let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_GLOBAL)
    static var coreDisplay: UnsafeMutableRawPointer? {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        return dlsym(rtldDefault, "CoreDisplay_DisplayCreateInfoDictionary") // loaded by SkyLight
            ?? dlopen("/System/Library/PrivateFrameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY)
    }
    static var displayServices: UnsafeMutableRawPointer? {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        return dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
            ?? dlsym(rtldDefault, "DisplayServicesGetBrightness") // already loaded?
    }

    private static func ptr(_ handle: UnsafeMutableRawPointer?, _ name: String) -> UnsafeMutableRawPointer? {
        guard let p = dlsym(handle, name) else {
            NSLog("MonitorBar: symbol not found: \(name)")
            return nil
        }
        return p
    }

    // IOAVServiceCreateWithService(CFAllocatorRef, io_service_t) -> IOAVService (+1)
    typealias CreateWithServiceFn = @convention(c) (CFAllocator?, io_service_t) -> UnsafeMutableRawPointer?
    static let IOAVServiceCreateWithService: CreateWithServiceFn? =
        ptr(iokit, "IOAVServiceCreateWithService").map { unsafeBitCast($0, to: CreateWithServiceFn.self) }

    // IOAVServiceWriteI2C(IOAVService, chipAddr, dataAddr, buf, len) -> IOReturn
    typealias WriteI2CFn = @convention(c) (UnsafeMutableRawPointer?, UInt32, UInt32, UnsafeMutablePointer<UInt8>, UInt32) -> Int32
    static let IOAVServiceWriteI2C: WriteI2CFn? =
        ptr(iokit, "IOAVServiceWriteI2C").map { unsafeBitCast($0, to: WriteI2CFn.self) }

    // IOAVServiceReadI2C(IOAVService, chipAddr, offset, buf, len) -> IOReturn
    typealias ReadI2CFn = @convention(c) (UnsafeMutableRawPointer?, UInt32, UInt32, UnsafeMutablePointer<UInt8>, UInt32) -> Int32
    static let IOAVServiceReadI2C: ReadI2CFn? =
        ptr(iokit, "IOAVServiceReadI2C").map { unsafeBitCast($0, to: ReadI2CFn.self) }

    // CoreDisplay_DisplayCreateInfoDictionary(CGDirectDisplayID) -> CFDictionaryRef (+1)
    typealias CreateInfoDictFn = @convention(c) (UInt32) -> UnsafeMutableRawPointer?
    static let CoreDisplay_DisplayCreateInfoDictionary: CreateInfoDictFn? =
        ptr(coreDisplay, "CoreDisplay_DisplayCreateInfoDictionary").map { unsafeBitCast($0, to: CreateInfoDictFn.self) }

    // DisplayServices brightness for built-in / Apple displays
    typealias GetBrightnessFn = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    typealias SetBrightnessFn = @convention(c) (UInt32, Float) -> Int32
    static let DisplayServicesGetBrightness: GetBrightnessFn? =
        ptr(displayServices, "DisplayServicesGetBrightness").map { unsafeBitCast($0, to: GetBrightnessFn.self) }
    static let DisplayServicesSetBrightness: SetBrightnessFn? =
        ptr(displayServices, "DisplayServicesSetBrightness").map { unsafeBitCast($0, to: SetBrightnessFn.self) }

    // CGSConfigureDisplayEnabled(CGDisplayConfigRef, displayID, enabled) -> CGError
    // True display disable — same mechanism clamshell mode uses. Found in SkyLight.
    typealias ConfigureDisplayEnabledFn = @convention(c) (UnsafeMutableRawPointer?, UInt32, Bool) -> Int32
    static let CGSConfigureDisplayEnabled: ConfigureDisplayEnabledFn? =
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSConfigureDisplayEnabled")
            .map { unsafeBitCast($0, to: ConfigureDisplayEnabledFn.self) }

    static func displayInfoDictionary(_ displayID: UInt32) -> [String: Any]? {
        guard let fn = CoreDisplay_DisplayCreateInfoDictionary, let raw = fn(displayID) else { return nil }
        let dict = Unmanaged<CFDictionary>.fromOpaque(raw).takeRetainedValue()
        return dict as? [String: Any]
    }
}
