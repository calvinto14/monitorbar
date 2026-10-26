import Foundation
import CoreGraphics

struct DisplayInfo: Identifiable {
    let id: CGDirectDisplayID
    let name: String
    let isBuiltin: Bool
    var isDisabled: Bool = false
    let ddc: DDCService? // nil for built-in / DDC-less displays
    let resolutionBadge: String

    var brightness: Float
    var volume: Float
    var contrast: Float = 0.50
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

enum DisplayStateCache {
    private static func brKey(_ id: CGDirectDisplayID) -> String { "cachedBrightness_\(id)" }
    private static func volKey(_ id: CGDirectDisplayID) -> String { "cachedVolume_\(id)" }

    static func brightness(for id: CGDirectDisplayID, fallback: Float = 0.75) -> Float {
        guard UserDefaults.standard.object(forKey: brKey(id)) != nil else { return fallback }
        return max(0, min(1, UserDefaults.standard.float(forKey: brKey(id))))
    }

    static func saveBrightness(_ value: Float, for id: CGDirectDisplayID) {
        UserDefaults.standard.set(max(0, min(1, value)), forKey: brKey(id))
    }

    static func volume(for id: CGDirectDisplayID, fallback: Float = 0.50) -> Float {
        guard UserDefaults.standard.object(forKey: volKey(id)) != nil else { return fallback }
        return max(0, min(1, UserDefaults.standard.float(forKey: volKey(id))))
    }

    static func saveVolume(_ value: Float, for id: CGDirectDisplayID) {
        UserDefaults.standard.set(max(0, min(1, value)), forKey: volKey(id))
    }
}

enum DisplayScanner {
    private static let savedBuiltinIDKey = "savedBuiltinDisplayID"
    private static let savedBuiltinNameKey = "savedBuiltinDisplayName"

    static var persistedBuiltinID: CGDirectDisplayID {
        let val = UserDefaults.standard.integer(forKey: savedBuiltinIDKey)
        return val > 0 ? CGDirectDisplayID(val) : 1
    }

    static var persistedBuiltinName: String {
        UserDefaults.standard.string(forKey: savedBuiltinNameKey) ?? "Built-in Liquid Retina"
    }

    /// Returns true if the display is macOS WindowServer's fake headless fallback ("unkn" / "virt")
    /// that gets spawned when all physical displays are disabled or unplugged.
    static func isDummyHeadlessDisplay(_ id: CGDirectDisplayID) -> Bool {
        let vendor = CGDisplayVendorNumber(id)
        let model = CGDisplayModelNumber(id)
        // 0x756e6b6e = 'unkn', 0x76697274 = 'virt'
        if vendor == 0x756e6b6e || model == 0x76697274 || vendor == 0 || vendor == 0xFFFFFFFF {
            return true
        }
        return false
    }

    /// Returns all real physical online displays (excluding macOS's "unkn"/"virt" dummy display).
    static func realOnlineDisplayIDs() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count))).filter { !isDummyHeadlessDisplay($0) }
    }

    static func current(existing: [DisplayInfo] = []) -> [DisplayInfo] {
        let online = realOnlineDisplayIDs()
        let ddcServices = DDC.services(for: online.filter { CGDisplayIsBuiltin($0) == 0 })

        var results: [DisplayInfo] = online.map { id in
            let isBuiltin = CGDisplayIsBuiltin(id) == 1
            let prev = existing.first(where: { $0.id == id })
            let ddcService = ddcServices.first(where: { $0.displayID == id }) ?? prev?.ddc
            let name = ddcService?.productName.nonEmpty
                ?? prev?.name.nonEmpty
                ?? (isBuiltin ? "Built-in Liquid Retina" : "Display \(id)")

            if isBuiltin {
                UserDefaults.standard.set(Int(id), forKey: savedBuiltinIDKey)
                UserDefaults.standard.set(name, forKey: savedBuiltinNameKey)
            }

            var initialBrightness = prev?.brightness ?? DisplayStateCache.brightness(for: id)
            if isBuiltin, let getBr = PrivateSymbols.DisplayServicesGetBrightness {
                var b: Float = initialBrightness
                if getBr(id, &b) == 0 {
                    initialBrightness = max(0, min(1, b))
                    DisplayStateCache.saveBrightness(initialBrightness, for: id)
                }
            }

            let initialVolume = prev?.volume ?? DisplayStateCache.volume(for: id)

            let w = CGDisplayPixelsWide(id)
            let h = CGDisplayPixelsHigh(id)
            let hz = Int((CGDisplayCopyDisplayMode(id)?.refreshRate ?? 60).rounded())
            let badge = hz > 0 ? "\(w)×\(h) · \(hz)Hz" : "\(w)×\(h)"

            return DisplayInfo(
                id: id,
                name: name,
                isBuiltin: isBuiltin,
                isDisabled: false,
                ddc: ddcService,
                resolutionBadge: badge,
                brightness: initialBrightness,
                volume: initialVolume
            )
        }

        // Always keep the Built-in Display card present even when disabled via CGSConfigureDisplayEnabled(false)
        if !results.contains(where: { $0.isBuiltin }) {
            let builtinID = persistedBuiltinID
            let prevBuiltin = existing.first(where: { $0.isBuiltin })
            results.append(
                DisplayInfo(
                    id: builtinID,
                    name: persistedBuiltinName,
                    isBuiltin: true,
                    isDisabled: true,
                    ddc: nil,
                    resolutionBadge: "OFF · Clamshell",
                    brightness: 0.0,
                    volume: prevBuiltin?.volume ?? 0.50
                )
            )
        }

        return results
    }
}
