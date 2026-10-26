import AppKit
import SwiftUI
import CoreGraphics

enum MenuBarIconChoice: String, CaseIterable, Identifiable {
    case sliders = "slider.horizontal.3"
    case display = "display"
    case dual = "display.2"
    case sun = "sun.max.circle"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .sliders: return "Sliders"
        case .display: return "Monitor"
        case .dual: return "Dual"
        case .sun: return "Sun"
        }
    }
}

final class MonitorViewModel: ObservableObject {
    @Published var displays: [DisplayInfo] = []
    @Published var nightShiftAvailable: Bool = false
    @Published var nightShiftEnabled: Bool = false
    @Published var cctMin: Float = 2700
    @Published var cctMax: Float = 6000
    @Published var cctKelvin: Float = 4100
    @Published var trueToneAvailable: Bool = false
    @Published var trueToneEnabled: Bool = false
    @Published var selectedIcon: MenuBarIconChoice {
        didSet {
            UserDefaults.standard.set(selectedIcon.rawValue, forKey: "menuBarIcon")
            onIconChanged?(selectedIcon)
        }
    }

    var onIconChanged: ((MenuBarIconChoice) -> Void)?
    var onLayoutChanged: (() -> Void)?
    private var ddcWorkItem: DispatchWorkItem?
    private var lastUserEditTime: [CGDirectDisplayID: Date] = [:]
    private var lastDDCPollTime: Date = .distantPast
    private var isPollingDDC: Bool = false

    init() {
        let saved = UserDefaults.standard.string(forKey: "menuBarIcon") ?? MenuBarIconChoice.sliders.rawValue
        self.selectedIcon = MenuBarIconChoice(rawValue: saved) ?? .sliders
        Self.ensureAtLeastOneDisplayOnline()
        self.displays = DisplayScanner.current(existing: [])
        syncSystemColorState()
    }

    var activeDisplayCount: Int {
        displays.filter { !$0.isDisabled }.count
    }

    private static let safetyLock = NSLock()
    private static var isWakingBuiltin = false

    /// Fail-safe: Filters out macOS WindowServer's fake "unkn"/"virt" (0x756e6b6e / 0x76697274) headless display.
    /// If no real physical external display is active and the built-in display is disabled,
    /// immediately force-enables the built-in display so the user is never left with a black screen.
    @discardableResult
    static func ensureAtLeastOneDisplayOnline() -> Bool {
        let realActive = DisplayScanner.realOnlineDisplayIDs().filter { CGDisplayIsActive($0) == 1 }
        let realExternalActive = realActive.contains(where: { CGDisplayIsBuiltin($0) == 0 })
        let builtinActive = realActive.contains(where: { CGDisplayIsBuiltin($0) == 1 })

        if !realExternalActive && !builtinActive {
            let builtinID = DisplayScanner.persistedBuiltinID
            forceEnableDisplay(builtinID)
            return true
        }
        return false
    }

    static func forceEnableDisplay(_ id: CGDirectDisplayID) {
        safetyLock.lock()
        if isWakingBuiltin {
            safetyLock.unlock()
            return
        }
        isWakingBuiltin = true
        safetyLock.unlock()
        defer {
            safetyLock.lock()
            isWakingBuiltin = false
            safetyLock.unlock()
        }

        if let fn = PrivateSymbols.CGSConfigureDisplayEnabled {
            for attempt in 1...6 {
                if CGDisplayIsActive(id) == 1 { break }
                var config: CGDisplayConfigRef?
                let e1 = CGBeginDisplayConfiguration(&config)
                let cfgPtr = config.map { UnsafeMutableRawPointer($0) }
                let e2 = fn(cfgPtr, id, true)
                let e3 = CGCompleteDisplayConfiguration(config, .permanently)
                let msg = "[\(Date())] forceEnableDisplay(\(id)) attempt=\(attempt) -> begin=\(e1.rawValue) cfg=\(e2) complete=\(e3.rawValue) activeNow=\(CGDisplayIsActive(id))\n"
                if let data = msg.data(using: .utf8) {
                    if FileManager.default.fileExists(atPath: "/tmp/mb.log"),
                       let fh = FileHandle(forUpdatingAtPath: "/tmp/mb.log") {
                        fh.seekToEndOfFile(); fh.write(data); fh.closeFile()
                    } else {
                        try? data.write(to: URL(fileURLWithPath: "/tmp/mb.log"))
                    }
                }
                if CGDisplayIsActive(id) == 1 { break }
                usleep(120_000)
            }
        }
        if let getBr = PrivateSymbols.DisplayServicesGetBrightness,
           let setBr = PrivateSymbols.DisplayServicesSetBrightness {
            var currentBr: Float = 0
            _ = getBr(id, &currentBr)
            if currentBr < 0.15 {
                let restored = max(0.60, DisplayStateCache.brightness(for: id, fallback: 0.75))
                _ = setBr(id, restored)
                DisplayStateCache.saveBrightness(restored, for: id)
            }
        }
    }

    private func syncSystemColorState() {
        if let ns = NightShift.status(), ns.available {
            nightShiftAvailable = true
            nightShiftEnabled = ns.enabled
            if let range = NightShift.cctRange(), range.max > range.min {
                cctMin = range.min
                cctMax = range.max
                if let liveCCT = NightShift.currentCCT(), liveCCT >= range.min && liveCCT <= range.max {
                    cctKelvin = liveCCT
                    UserDefaults.standard.set(liveCCT, forKey: "cachedCCTKelvin")
                } else if UserDefaults.standard.object(forKey: "cachedCCTKelvin") != nil {
                    cctKelvin = UserDefaults.standard.float(forKey: "cachedCCTKelvin")
                }
            }
        } else {
            nightShiftAvailable = false
        }

        if let tt = NightShift.trueTone, tt.available {
            trueToneAvailable = true
            trueToneEnabled = tt.enabled
        } else {
            trueToneAvailable = false
        }
    }

    func refresh(forceDDCPoll: Bool = false) {
        Self.ensureAtLeastOneDisplayOnline()

        let prevCount = displays.count
        let prevDisabled = displays.map(\.isDisabled)

        let scanned = DisplayScanner.current(existing: displays)
        displays = scanned
        syncSystemColorState()

        if scanned.count != prevCount || scanned.map(\.isDisabled) != prevDisabled {
            DispatchQueue.main.async { [weak self] in
                self?.onLayoutChanged?()
            }
        }

        let shouldPollDDC = forceDDCPoll || Date().timeIntervalSince(lastDDCPollTime) > 20
        guard shouldPollDDC, !isPollingDDC else { return }
        isPollingDDC = true

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            var changed = false
            let snapshot = self.displays

            var hwReadings: [CGDirectDisplayID: (br: Float?, vol: Float?)] = [:]
            for d in snapshot where !d.isDisabled {
                guard let svc = d.ddc?.service else { continue }
                var brVal: Float?
                var volVal: Float?
                if let br = DDC.read(svc, command: VCP.brightness), br.max > 0 {
                    brVal = max(0, min(1, Float(br.current) / Float(br.max)))
                }
                if let vol = DDC.read(svc, command: VCP.volume), vol.max > 0 {
                    volVal = max(0, min(1, Float(vol.current) / Float(vol.max)))
                }
                hwReadings[d.id] = (brVal, volVal)
            }

            DispatchQueue.main.async {
                self.isPollingDDC = false
                self.lastDDCPollTime = Date()
                let now = Date()

                for i in self.displays.indices {
                    let id = self.displays[i].id
                    if let lastEdit = self.lastUserEditTime[id], now.timeIntervalSince(lastEdit) < 2.0 {
                        continue
                    }
                    if let reading = hwReadings[id] {
                        if let br = reading.br, abs(self.displays[i].brightness - br) > 0.015 {
                            self.displays[i].brightness = br
                            DisplayStateCache.saveBrightness(br, for: id)
                            changed = true
                        }
                        if let vol = reading.vol, abs(self.displays[i].volume - vol) > 0.015 {
                            self.displays[i].volume = vol
                            DisplayStateCache.saveVolume(vol, for: id)
                            changed = true
                        }
                    }
                }
                if changed {
                    self.onLayoutChanged?()
                }
            }
        }
    }

    func setBrightness(for displayID: CGDirectDisplayID, value: Float) {
        let clamped = max(0, min(1, value))
        lastUserEditTime[displayID] = Date()
        DisplayStateCache.saveBrightness(clamped, for: displayID)

        if let idx = displays.firstIndex(where: { $0.id == displayID }) {
            if displays[idx].isBuiltin && displays[idx].isDisabled && clamped > 0.02 {
                setBuiltinEnabled(true)
            }
            displays[idx].brightness = clamped
            if let service = displays[idx].ddc?.service {
                let raw = UInt16((clamped * 100).rounded())
                scheduleDDC {
                    _ = DDC.write(service, command: VCP.brightness, value: raw)
                }
            } else if let setBr = PrivateSymbols.DisplayServicesSetBrightness {
                _ = setBr(displayID, clamped)
            }
        }
    }

    func setVolume(for displayID: CGDirectDisplayID, value: Float) {
        let clamped = max(0, min(1, value))
        lastUserEditTime[displayID] = Date()
        DisplayStateCache.saveVolume(clamped, for: displayID)

        if let idx = displays.firstIndex(where: { $0.id == displayID }) {
            displays[idx].volume = clamped
            if let service = displays[idx].ddc?.service {
                let raw = UInt16((clamped * 100).rounded())
                scheduleDDC {
                    _ = DDC.write(service, command: VCP.volume, value: raw)
                }
            }
        }
    }

    func switchInput(for displayID: CGDirectDisplayID, code: UInt16) {
        guard let service = displays.first(where: { $0.id == displayID })?.ddc?.service else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            _ = DDC.write(service, command: VCP.input, value: code)
        }
    }

    var canDisableBuiltin: Bool {
        displays.contains(where: { !$0.isBuiltin && !$0.isDisabled })
    }

    func setBuiltinEnabled(_ enabled: Bool) {
        guard let fn = PrivateSymbols.CGSConfigureDisplayEnabled else { return }
        let id = displays.first(where: { $0.isBuiltin })?.id ?? DisplayScanner.persistedBuiltinID
        guard id != 0 else { return }

        if !enabled && !canDisableBuiltin {
            NSLog("MonitorBar SAFETY: Refusing to disable built-in display because no real external monitor is active.")
            return
        }

        if enabled {
            Self.forceEnableDisplay(id)
        } else {
            var config: CGDisplayConfigRef?
            CGBeginDisplayConfiguration(&config)
            let cfgPtr = config.map { UnsafeMutableRawPointer($0) }
            _ = fn(cfgPtr, id, false)
            _ = CGCompleteDisplayConfiguration(config, .forSession)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            self.refresh(forceDDCPoll: false)
        }
    }

    func dimBuiltinToBlack(displayID: CGDirectDisplayID) {
        setBrightness(for: displayID, value: 0.0)
    }

    func setNightShift(_ enabled: Bool) {
        nightShiftEnabled = enabled
        NightShift.setEnabled(enabled)
    }

    func setWarmthKelvin(_ kelvin: Float) {
        let clamped = max(cctMin, min(cctMax, kelvin))
        cctKelvin = clamped
        UserDefaults.standard.set(clamped, forKey: "cachedCCTKelvin")
        NightShift.setCCT(clamped)
    }

    func setTrueTone(_ enabled: Bool) {
        trueToneEnabled = enabled
        _ = NightShift.trueTone?.setEnabled(enabled)
    }

    private func scheduleDDC(_ block: @escaping () -> Void) {
        ddcWorkItem?.cancel()
        let item = DispatchWorkItem(block: block)
        ddcWorkItem = item
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.03, execute: item)
    }
}

// MARK: - Custom Control Center Pill Slider

struct PillSlider: View {
    let icon: String
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let accentGradient: LinearGradient
    let badgeText: String
    var onChange: (Float) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label(title, systemImage: icon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(badgeText)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .monospacedDigit()
            }

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let fraction = CGFloat((value - range.lowerBound) / max(0.0001, range.upperBound - range.lowerBound))
                let clampedFrac = max(0, min(1, fraction))
                let fillWidth = max(20, width * clampedFrac)
                let knobOffset = max(2, min(width - 20, width * clampedFrac - 9))

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.10))
                        .overlay(
                            Capsule().strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
                        )

                    Capsule()
                        .fill(accentGradient)
                        .frame(width: fillWidth)

                    Circle()
                        .fill(Color.white)
                        .shadow(color: .black.opacity(0.28), radius: 3, x: 0, y: 1)
                        .frame(width: 18, height: 18)
                        .offset(x: knobOffset)
                }
                .clipped()
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            let pct = Float(max(0, min(1, gesture.location.x / width)))
                            let newVal = range.lowerBound + pct * (range.upperBound - range.lowerBound)
                            value = newVal
                            onChange(newVal)
                        }
                )
            }
            .frame(height: 22)
        }
    }
}

// MARK: - Main Control Center Popover View

struct ControlCenterView: View {
    @ObservedObject var vm: MonitorViewModel

    private let inputs: [(String, UInt16)] = [
        ("HDMI 1", 0x11),
        ("HDMI 2", 0x12),
        ("DP 1", 0x0F),
        ("DP 2", 0x10),
        ("USB-C", 0x0B)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.cyan, Color.blue],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 26, height: 26)
                    Image(systemName: vm.selectedIcon.rawValue)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("MonitorBar")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                    Text("\(vm.activeDisplayCount) Active · Auto-Wake Protected")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    vm.refresh(forceDDCPoll: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(6)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("Sync Hardware DDC Values")
            }

            // Display Cards
            ForEach($vm.displays) { $display in
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: display.isBuiltin ? "laptopcomputer" : "display")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(display.isDisabled ? .orange : .cyan)
                        Text(display.name)
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                        Spacer()
                        Text(display.resolutionBadge)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(display.isDisabled ? .orange : .secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule().fill(display.isDisabled ? Color.orange.opacity(0.16) : Color.primary.opacity(0.07))
                            )
                    }

                    // Brightness Slider
                    PillSlider(
                        icon: "sun.max.fill",
                        title: display.isDisabled ? "Brightness (Drag to Wake)" : "Brightness",
                        value: $display.brightness,
                        range: 0...1,
                        accentGradient: LinearGradient(
                            colors: display.isDisabled
                                ? [Color.gray.opacity(0.5), Color.gray.opacity(0.7)]
                                : [Color(red: 0.0, green: 0.72, blue: 1.0), Color(red: 0.35, green: 0.92, blue: 1.0)],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        badgeText: display.isDisabled ? "OFF" : "\(Int((display.brightness * 100).rounded()))%"
                    ) { newVal in
                        vm.setBrightness(for: display.id, value: newVal)
                    }

                    // External DDC Controls: Volume + Input Pills
                    if display.ddc?.service != nil {
                        PillSlider(
                            icon: "speaker.wave.2.fill",
                            title: "Volume",
                            value: $display.volume,
                            range: 0...1,
                            accentGradient: LinearGradient(
                                colors: [Color.indigo, Color.cyan],
                                startPoint: .leading,
                                endPoint: .trailing
                            ),
                            badgeText: "\(Int((display.volume * 100).rounded()))%"
                        ) { newVal in
                            vm.setVolume(for: display.id, value: newVal)
                        }

                        VStack(alignment: .leading, spacing: 5) {
                            Text("Input Source (KVM)")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            HStack(spacing: 5) {
                                ForEach(inputs, id: \.0) { item in
                                    Button {
                                        vm.switchInput(for: display.id, code: item.1)
                                    } label: {
                                        Text(item.0)
                                            .font(.system(size: 10, weight: .semibold))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 5)
                                            .background(
                                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                    .fill(Color.primary.opacity(0.09))
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    // Built-in Display Power Actions
                    if display.isBuiltin {
                        if display.isDisabled {
                            Button {
                                vm.setBuiltinEnabled(true)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "power.circle.fill")
                                        .font(.system(size: 13, weight: .bold))
                                    Text("Turn On Built-in Display")
                                        .font(.system(size: 11.5, weight: .bold))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color.green.opacity(0.22))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .strokeBorder(Color.green.opacity(0.45), lineWidth: 1)
                                        )
                                )
                                .foregroundStyle(.green)
                            }
                            .buttonStyle(.plain)
                        } else {
                            HStack(spacing: 6) {
                                Button {
                                    vm.setBuiltinEnabled(false)
                                } label: {
                                    Label("Turn Off Display", systemImage: "power")
                                        .font(.system(size: 11, weight: .semibold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 6)
                                        .background(
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .fill(vm.canDisableBuiltin ? Color.red.opacity(0.16) : Color.primary.opacity(0.05))
                                        )
                                        .foregroundStyle(vm.canDisableBuiltin ? .red : .secondary)
                                }
                                .buttonStyle(.plain)
                                .disabled(!vm.canDisableBuiltin)
                                .help(vm.canDisableBuiltin ? "Disable Built-in Display (Auto-wakes if external monitor is unplugged)" : "Connect an external monitor first")

                                Button {
                                    vm.dimBuiltinToBlack(displayID: display.id)
                                } label: {
                                    Label("Blackout", systemImage: "moon.zzz.fill")
                                        .font(.system(size: 11, weight: .medium))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 6)
                                        .background(
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .fill(Color.primary.opacity(0.08))
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(11)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(display.isDisabled ? Color.orange.opacity(0.35) : Color.white.opacity(0.09), lineWidth: 0.8)
                        )
                )
            }

            // Night Shift & True Tone Card
            if vm.nightShiftAvailable {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("Night Shift & Color", systemImage: "moon.stars.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.orange)
                        Spacer()
                        HStack(spacing: 6) {
                            if vm.trueToneAvailable {
                                Button {
                                    vm.setTrueTone(!vm.trueToneEnabled)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "sparkles")
                                            .font(.system(size: 10))
                                        Text("True Tone")
                                            .font(.system(size: 10.5, weight: .semibold))
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(
                                        Capsule().fill(vm.trueToneEnabled ? Color.cyan.opacity(0.24) : Color.primary.opacity(0.08))
                                    )
                                    .foregroundStyle(vm.trueToneEnabled ? .cyan : .secondary)
                                }
                                .buttonStyle(.plain)
                            }

                            Button {
                                vm.setNightShift(!vm.nightShiftEnabled)
                            } label: {
                                Text(vm.nightShiftEnabled ? "Warm On" : "Off")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(
                                        Capsule().fill(vm.nightShiftEnabled ? Color.orange.opacity(0.28) : Color.primary.opacity(0.08))
                                    )
                                    .foregroundStyle(vm.nightShiftEnabled ? .orange : .secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    PillSlider(
                        icon: "thermometer.sun.fill",
                        title: "Color Temperature",
                        value: $vm.cctKelvin,
                        range: vm.cctMin...vm.cctMax,
                        accentGradient: LinearGradient(
                            colors: [Color.orange, Color.yellow, Color.cyan],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        badgeText: "\(Int(vm.cctKelvin.rounded()))K"
                    ) { newKelvin in
                        if !vm.nightShiftEnabled {
                            vm.setNightShift(true)
                        }
                        vm.setWarmthKelvin(newKelvin)
                    }
                }
                .padding(11)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.8)
                        )
                )
            }

            // Menu Bar Icon Switcher + Quit Footer
            HStack(spacing: 6) {
                Text("Icon:")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                ForEach(MenuBarIconChoice.allCases) { choice in
                    Button {
                        vm.selectedIcon = choice
                    } label: {
                        Image(systemName: choice.rawValue)
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 26, height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(vm.selectedIcon == choice ? Color.cyan.opacity(0.24) : Color.primary.opacity(0.06))
                            )
                            .foregroundStyle(vm.selectedIcon == choice ? .cyan : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Menu Bar Icon: \(choice.label)")
                }
                Spacer()
                Button {
                    MonitorViewModel.forceEnableDisplay(DisplayScanner.persistedBuiltinID)
                    NSApplication.shared.terminate(nil)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "xmark.circle.fill")
                        Text("Quit")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .frame(width: 344)
        .fixedSize(horizontal: true, vertical: true)
    }
}

// MARK: - Status Item + Popover Controller + Unplug Watchdog

private func displayReconfigCallback(
    _ display: CGDirectDisplayID,
    _ flags: CGDisplayChangeSummaryFlags,
    _ userInfo: UnsafeMutableRawPointer?
) {
    // Only act after WindowServer finishes its own transaction (.beginConfigurationFlag is cleared)
    guard let userInfo, !flags.contains(.beginConfigurationFlag) else { return }
    let controller = Unmanaged<MenuBarController>.fromOpaque(userInfo).takeUnretainedValue()
    DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.10) {
        MonitorViewModel.ensureAtLeastOneDisplayOnline()
        DispatchQueue.main.async {
            controller.handleDisplayReconfiguration()
        }
    }
}

final class MenuBarController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let viewModel = MonitorViewModel()
    private var hostingController: NSHostingController<ControlCenterView>!
    private var eventMonitor: Any?
    private var keyMonitor: Any?
    private var watchdogSource: DispatchSourceTimer?

    func start() {
        updateStatusIcon(viewModel.selectedIcon)
        viewModel.onIconChanged = { [weak self] icon in
            self?.updateStatusIcon(icon)
        }
        viewModel.onLayoutChanged = { [weak self] in
            self?.syncPopoverSize()
        }

        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover(_:))
        statusItem.button?.imagePosition = .imageOnly

        let rootView = ControlCenterView(vm: viewModel)
        hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = [.preferredContentSize]

        popover.behavior = .transient
        popover.animates = false
        popover.contentViewController = hostingController

        viewModel.refresh(forceDDCPoll: true)
        syncPopoverSize()

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRegisterReconfigurationCallback(displayReconfigCallback, selfPtr)

        // High-priority background DispatchSourceTimer (runs even if AppKit main RunLoop is paused when headless)
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            if MonitorViewModel.ensureAtLeastOneDisplayOnline() {
                DispatchQueue.main.async {
                    self?.viewModel.refresh(forceDDCPoll: false)
                }
            }
        }
        timer.resume()
        watchdogSource = timer

        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.systemDefined, .keyDown]) { [weak self] event in
            guard let self else { return }
            if event.type == .systemDefined && event.subtype.rawValue == 8 {
                let keyCode = (event.data1 & 0xFFFF0000) >> 16
                if keyCode == 2 {
                    let builtinID = DisplayScanner.persistedBuiltinID
                    if CGDisplayIsActive(builtinID) == 0 {
                        MonitorViewModel.forceEnableDisplay(builtinID)
                        self.viewModel.refresh(forceDDCPoll: false)
                    }
                }
            } else if event.type == .keyDown {
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if flags == [.control, .option, .command], event.charactersIgnoringModifiers?.lowercased() == "b" {
                    let builtinID = DisplayScanner.persistedBuiltinID
                    let currentlyActive = CGDisplayIsActive(builtinID) != 0
                    self.viewModel.setBuiltinEnabled(!currentlyActive)
                }
            }
        }

        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.popover.isShown else { return }
            self.popover.performClose(nil)
        }
    }

    func handleDisplayReconfiguration() {
        MonitorViewModel.ensureAtLeastOneDisplayOnline()
        let wasShown = popover.isShown
        if wasShown {
            popover.performClose(nil)
        }
        viewModel.refresh(forceDDCPoll: false)
        if wasShown {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, let button = self.statusItem.button, button.window != nil else { return }
                self.syncPopoverSize()
                self.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                self.popover.contentViewController?.view.window?.makeKey()
            }
        }
    }

    private func syncPopoverSize() {
        guard let view = hostingController?.view else { return }
        view.layoutSubtreeIfNeeded()
        let fitting = view.fittingSize
        if fitting.width > 0 && fitting.height > 0 {
            popover.contentSize = fitting
        }
    }

    private func updateStatusIcon(_ choice: MenuBarIconChoice) {
        let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        let img = NSImage(systemSymbolName: choice.rawValue, accessibilityDescription: "MonitorBar")?
            .withSymbolConfiguration(config)
        img?.isTemplate = true
        statusItem.button?.image = img
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        if popover.isShown {
            popover.performClose(sender)
        } else if let button = statusItem.button {
            viewModel.refresh(forceDDCPoll: false)
            syncPopoverSize()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}
