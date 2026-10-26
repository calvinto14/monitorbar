import Foundation

// Night Shift + True Tone control via Apple's private CoreBrightness framework.
// Method signatures verified at runtime on macOS 26 (see type encodings).
// This is the same mechanism System Settings and menu-bar utilities use.

@objc protocol CBBlueLight {
    var supported: Bool { get }
    @objc func setEnabled(_ enabled: Bool) -> Bool
    @objc func setMode(_ mode: Int32) -> Bool
    @objc func getCCT(_ cct: UnsafeMutablePointer<Float>) -> Bool
    @objc func setCCT(_ cct: Float, commit: Bool) -> Bool
    @objc func getStrength(_ strength: UnsafeMutablePointer<Float>) -> Bool
    @objc func setStrength(_ strength: Float, commit: Bool) -> Bool
    @objc func getBlueLightStatus(_ status: UnsafeMutableRawPointer?) -> Bool
    @objc func getCCTRange(_ range: UnsafeMutableRawPointer?) -> Bool
}

@objc protocol CBTrueTone {
    var available: Bool { get }
    var enabled: Bool { get }
    @objc func setEnabled(_ enabled: Bool) -> Bool
}

enum NightShift {
    static let blueLight: CBBlueLight? = {
        _ = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY)
        guard let cls = NSClassFromString("CBBlueLightClient") as? NSObject.Type else { return nil }
        return unsafeBitCast(cls.init(), to: CBBlueLight.self)
    }()

    static let trueTone: CBTrueTone? = {
        _ = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY)
        guard let cls = NSClassFromString("CBTrueToneClient") as? NSObject.Type else { return nil }
        return unsafeBitCast(cls.init(), to: CBTrueTone.self)
    }()

    struct Status {
        let available: Bool
        let enabled: Bool
        let active: Bool
        let mode: Int32
    }

    /// Reads the real Night Shift state (reflects System Settings changes too).
    /// Struct layout per encoding {?=BBBi{...}QB}: three BOOLs then an int32 mode.
    static func status() -> Status? {
        guard let client = blueLight else { return nil }
        var result: Status?
        var buf = [UInt8](repeating: 0, count: 128)
        buf.withUnsafeMutableBytes { raw in
            guard client.getBlueLightStatus(raw.baseAddress) else { return }
            let available = raw[0] != 0
            let enabled = raw[1] != 0
            let active = raw[2] != 0
            let mode = raw.loadUnaligned(fromByteOffset: 4, as: Int32.self)
            result = Status(available: available, enabled: enabled, active: active, mode: mode)
        }
        return result
    }

    /// CCT range triplet (three floats — semantics logged; [0]=warm end, [1]=neutral end expected).
    static func cctRange() -> (min: Float, max: Float, step: Float)? {
        guard let client = blueLight else { return nil }
        var buf = [UInt8](repeating: 0, count: 64)
        var result: (Float, Float, Float)?
        buf.withUnsafeMutableBytes { raw in
            guard client.getCCTRange(raw.baseAddress) else { return }
            let f0 = raw.loadUnaligned(fromByteOffset: 0, as: Float.self)
            let f1 = raw.loadUnaligned(fromByteOffset: 4, as: Float.self)
            let f2 = raw.loadUnaligned(fromByteOffset: 8, as: Float.self)
            NSLog("MonitorBar: CCT range triplet = (%f, %f, %f)", f0, f1, f2)
            result = (f0, f1, f2)
        }
        guard let r = result else { return nil }
        // Lower Kelvin = warmer; ensure min is the warm end regardless of order
        let lo = min(r.0, r.1), hi = max(r.0, r.1)
        return (lo, hi, r.2)
    }

    static func currentCCT() -> Float? {
        guard let client = blueLight else { return nil }
        var cct: Float = 0
        return client.getCCT(&cct) ? cct : nil
    }

    static func setEnabled(_ on: Bool) {
        _ = blueLight?.setEnabled(on)
        _ = blueLight?.setMode(on ? 1 : 0) // 1 = on until schedule, 0 = off
    }

    static func setCCT(_ kelvin: Float) {
        _ = blueLight?.setCCT(kelvin, commit: true)
    }
}
