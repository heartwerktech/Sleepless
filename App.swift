// App.swift. Sleepless: a standalone menu-bar utility that keeps your Mac awake
// normally (via IOKit idle-sleep assertion, default ON) and optionally with the
// lid closed (on battery, no external display) via `pmset disablesleep`.
//
// Mechanism:
//   Normal awake (default ON, no root):
//     IOKit IOPMAssertion (PreventUserIdleSystemSleep) — auto-releases on quit/crash.
//   Lid-closed awake (opt-in, via scoped /etc/sudoers.d drop-in):
//     ON : sudo pmset -a disablesleep 1
//     OFF: sudo pmset -a disablesleep 0
//     READ (no root): pmset -g (1 = ON, 0 or absent in a complete report = OFF)
//   disablesleep is runtime-only and resets to 0 on reboot; the app never auto re-arms it.
//
// Fail-safe protections layer on top (no root daemon):
//   1. Auto-off timer (Off / 15m / 30m / 1h / 2h / 4h / 8h) — one-shot in-memory Timer.
//   2. Battery-floor cutoff (5%–50%, default 15%) — always wins on battery.
//   3. Low-Power-Mode auto-off — on battery, steps aside unless forced on this session.
//   4. Thermal cutoff on AC or battery: CPU temperature limit (60–95 °C or Off, default
//      80 °C, mean of the hottest 60% of CPU die sensors) and macOS thermalState limit
//      (Fair / Serious / Critical / Off, default Serious), with a 30-minute graph.
//   5. Crash safety: signal handlers plus a detached, unprivileged watchdog loop that
//      retries `disablesleep 0` if the app dies or its lease goes stale for 2 minutes.
//
// Build: Command Line Tools `swiftc`, NO Xcode project.
//   swiftc -O -parse-as-library -target arm64-apple-macos26.0 -framework AppKit \
//          -framework ServiceManagement -framework IOKit App.swift -o /tmp/Sleepless
import AppKit
import IOKit.pwr_mgt
import ServiceManagement

// MARK: - Tunables & Persistence Keys
private let pollInterval: TimeInterval = 60

private let floorKey = "batteryFloorPercent"
private let floorDefault = 15
private let floorMin = 5
private let floorMax = 50

private let timerStopMinutes = [0, 15, 30, 60, 120, 240, 480]
private let timerStopLabels = ["Off", "15m", "30m", "1h", "2h", "4h", "8h"]

private let thermalKey = "thermalCutoffTempC"
private let thermalStateKey = "thermalStateCutoffLevel"
private let lastStopKey = "lastStopReason"
private let grayGlassKey = "grayGlass"
private let thermalStopTemps = [60, 65, 70, 75, 80, 85, 90, 95, 0]       // 0 = Off (far right)
private let thermalDefaultTemp = 80
private let thermalStateStops = [1, 2, 3, 0]                             // Fair, Serious, Critical, Off (far right)
private let thermalStateDefault = 2                                      // Serious
private let thermalSampleInterval: TimeInterval = 15
private let thermalHistoryWindow: TimeInterval = 30 * 60                 // 30 minutes
private let leaseRefreshInterval: TimeInterval = 30
private let leaseMaxAgeSeconds = 120                                     // 2-minute freeze watchdog

private func thermalCutoffRisk(_ tempC: Int) -> (label: String, color: NSColor) {
    switch tempC {
    case 0:       return ("SoC limit off", glassRed)
    case ...70:   return ("Safe", glassMint)
    case 71...80: return ("Balanced", brandAccentSoft)
    case 81...90: return ("High limit", glassAmber)
    default:      return ("Extreme limit", glassRed)
    }
}

private func thermalStateStopDisplay(_ level: Int) -> (label: String, color: NSColor) {
    switch level {
    case 1:  return ("Fair",     .systemYellow)
    case 2:  return ("Serious",  glassAmber)
    case 3:  return ("Critical", glassRed)
    default: return ("Off",      glassRed)
    }
}

private func cpuTicks() -> [integer_t]? {
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    var count = mach_msg_type_number_t(CPU_STATE_MAX)
    var ticks = [integer_t](repeating: 0, count: Int(count))
    guard host_statistics(host, HOST_CPU_LOAD_INFO, &ticks, &count) == KERN_SUCCESS,
          count == CPU_STATE_MAX else { return nil }
    return ticks
}

private func cpuUsage(from previous: [integer_t]?, to current: [integer_t]?) -> Double? {
    guard let previous, let current else { return nil }
    // Mach reports cumulative 32-bit counters summed across all cores. Each can wrap independently.
    let delta = zip(current, previous).map { Double(UInt32(bitPattern: $0 &- $1)) }
    let total = delta.reduce(0, +)
    return total > 0 ? 100 * (total - delta[Int(CPU_STATE_IDLE)]) / total : nil
}

private struct ThermalSample {
    let date: Date
    let tempC: Double?
    let state: ProcessInfo.ThermalState
    let cpuPercent: Double?

    var isFresh: Bool {
        let age = -date.timeIntervalSinceNow
        return age >= 0 && age <= 2 * thermalSampleInterval
    }
}

// Exact 80-byte AppleSMC user-client struct layout (non-root read-only access).
private struct SMCKeyData_t {
    var key: UInt32 = 0
    var versMajor: UInt8 = 0
    var versMinor: UInt8 = 0
    var versBuild: UInt8 = 0
    var versReserved: UInt8 = 0
    var versRelease: UInt16 = 0
    var pad1: UInt16 = 0
    var pLimitVersion: UInt16 = 0
    var pLimitLength: UInt16 = 0
    var cpuPLimit: UInt32 = 0
    var gpuPLimit: UInt32 = 0
    var memPLimit: UInt32 = 0
    var dataSize: UInt32 = 0
    var dataType: UInt32 = 0
    var dataAttributes: UInt8 = 0
    var pad2: (UInt8, UInt8, UInt8) = (0, 0, 0)
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var pad3: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
               (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
}

// Non-root CPU die temperature reader. Primary: the PMU "tdie" die sensors via the
// private IOKit HID event system (they track macOS thermal pressure). Fallback: AppleSMC
// Te*/Tp* (Apple Silicon) or TC* (Intel) keys; on Apple Silicon many of those are
// hotspot sensors that read 20-30 °C above the die under load. Reports the mean of the
// hottest 60% of sensors, averaged across 5x 20ms bursts to avoid jitter.
private final class ThermalSensor: @unchecked Sendable {
    private struct SMCKeyMeta {
        let key: UInt32
        let dataSize: UInt32
        let isFloat: Bool   // true = "flt " (4B), false = "sp78" (2B)
    }

    private typealias CreateFn = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias SetMatchFn = @convention(c) (AnyObject, CFDictionary) -> Void
    private typealias CopyServicesFn = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
    private typealias CopyEventFn = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias GetFloatFn = @convention(c) (AnyObject, Int32) -> Double
    private typealias CopyPropFn = @convention(c) (AnyObject, CFString) -> Unmanaged<AnyObject>?

    private let lock = NSLock()
    private var smcConn: io_connect_t = 0
    private var cpuKeys: [SMCKeyMeta] = []

    // HID die sensors (primary source)
    private var hidClient: AnyObject?
    private var hidCopyServices: CopyServicesFn?
    private var hidCopyEvent: CopyEventFn?
    private var hidGetFloat: GetFloatFn?
    private var hidCopyProp: CopyPropFn?

    init() {
        setupSMC()
        setupHIDFallback()
    }

    deinit {
        if smcConn != 0 { IOServiceClose(smcConn) }
    }

    private static func fourCC(_ s: String) -> UInt32 {
        s.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func fromFourCC(_ v: UInt32) -> String {
        String(bytes: [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff),
                       UInt8((v >> 8) & 0xff), UInt8(v & 0xff)], encoding: .ascii) ?? "????"
    }

    private func smcCall(_ input: inout SMCKeyData_t) -> (kern_return_t, SMCKeyData_t) {
        var output = SMCKeyData_t()
        var outSize = MemoryLayout<SMCKeyData_t>.size
        let r = IOConnectCallStructMethod(smcConn, 2, &input, MemoryLayout<SMCKeyData_t>.size, &output, &outSize)
        return (r, output)
    }

    private func setupSMC() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        var conn: io_connect_t = 0
        let kr = IOServiceOpen(service, mach_task_self_, 0, &conn)
        IOObjectRelease(service)
        guard kr == kIOReturnSuccess, conn != 0 else { return }
        smcConn = conn

        var countInp = SMCKeyData_t()
        countInp.key = Self.fourCC("#KEY")
        countInp.data8 = 9 // kSMCGetKeyInfo
        let (r1, co1) = smcCall(&countInp)
        guard r1 == kIOReturnSuccess, co1.result == 0 else { return }
        countInp.dataSize = co1.dataSize
        countInp.data8 = 5 // kSMCReadKey
        let (r2, co2) = smcCall(&countInp)
        guard r2 == kIOReturnSuccess, co2.result == 0 else { return }
        let keyCount = (UInt32(co2.bytes.0) << 24) | (UInt32(co2.bytes.1) << 16)
                     | (UInt32(co2.bytes.2) << 8) | UInt32(co2.bytes.3)

        let fltType = Self.fourCC("flt ")
        let sp78Type = Self.fourCC("sp78")

        // Discover CPU core temperature keys once:
        // Apple Silicon uses Te0* (efficiency cores) and Tp0*/Tp1*/Tp2* (performance cores),
        // skipping aggregate max keys (Tex*/Tpx*). Each core's current sensor is cached.
        var found: [SMCKeyMeta] = []
        for i in 0..<keyCount {
            var idxInp = SMCKeyData_t()
            idxInp.data8 = 8 // kSMCGetKeyFromIndex
            idxInp.data32 = i
            let (ri, oi) = smcCall(&idxInp)
            guard ri == kIOReturnSuccess, oi.result == 0 else { continue }
            let name = Self.fromFourCC(oi.key)
            let isAppleSiliconCPU = (name.hasPrefix("Te") || name.hasPrefix("Tp"))
                                 && !name.hasPrefix("Tex") && !name.hasPrefix("Tpx")
            let isIntelCPU = name.hasPrefix("TC") && (name.hasSuffix("C") || name.hasSuffix("D") || name.hasSuffix("P"))
            guard isAppleSiliconCPU || isIntelCPU else { continue }

            var infoInp = SMCKeyData_t()
            infoInp.key = oi.key
            infoInp.data8 = 9
            let (rk, ok) = smcCall(&infoInp)
            guard rk == kIOReturnSuccess, ok.result == 0 else { continue }
            let isFloat = (ok.dataType == fltType && ok.dataSize == 4)
            let isSP78 = (ok.dataType == sp78Type && ok.dataSize == 2)
            guard isFloat || isSP78 else { continue }

            let meta = SMCKeyMeta(key: oi.key, dataSize: ok.dataSize, isFloat: isFloat)
            if let v = readSMCKeyLocked(meta), v > 15 && v < 118 {
                found.append(meta)
            }
        }
        cpuKeys = found
    }

    private func readSMCKeyLocked(_ meta: SMCKeyMeta) -> Double? {
        var inp = SMCKeyData_t()
        inp.key = meta.key
        inp.dataSize = meta.dataSize
        inp.data8 = 5 // kSMCReadKey
        let (r, o) = smcCall(&inp)
        guard r == kIOReturnSuccess, o.result == 0 else { return nil }
        if meta.isFloat {
            let bits = UInt32(o.bytes.0) | (UInt32(o.bytes.1) << 8)
                     | (UInt32(o.bytes.2) << 16) | (UInt32(o.bytes.3) << 24)
            return Double(Float(bitPattern: bits))
        } else {
            let raw = Int16(bitPattern: (UInt16(o.bytes.0) << 8) | UInt16(o.bytes.1))
            return Double(raw) / 256.0
        }
    }

    private func setupHIDFallback() {
        guard let h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
              let sCreate = dlsym(h, "IOHIDEventSystemClientCreate"),
              let sMatch = dlsym(h, "IOHIDEventSystemClientSetMatching"),
              let sServices = dlsym(h, "IOHIDEventSystemClientCopyServices"),
              let sEvent = dlsym(h, "IOHIDServiceClientCopyEvent"),
              let sFloat = dlsym(h, "IOHIDEventGetFloatValue"),
              let sProp = dlsym(h, "IOHIDServiceClientCopyProperty") else { return }
        let create = unsafeBitCast(sCreate, to: CreateFn.self)
        let setMatch = unsafeBitCast(sMatch, to: SetMatchFn.self)
        guard let c = create(kCFAllocatorDefault)?.takeRetainedValue() else { return }
        setMatch(c, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        hidClient = c
        hidCopyServices = unsafeBitCast(sServices, to: CopyServicesFn.self)
        hidCopyEvent = unsafeBitCast(sEvent, to: CopyEventFn.self)
        hidGetFloat = unsafeBitCast(sFloat, to: GetFloatFn.self)
        hidCopyProp = unsafeBitCast(sProp, to: CopyPropFn.self)
    }

    /// Mean of the hottest 60% of readings: ignores idle or parked cores without
    /// letting a single hot core trip the cutoff.
    private static func hottestShareMean(_ temps: [Double]) -> Double {
        let n = max(1, Int((Double(temps.count) * 0.6).rounded(.up)))
        let top = temps.sorted(by: >).prefix(n)
        return top.reduce(0, +) / Double(top.count)
    }

    /// Single-pass reading: hottest 60% of CPU die sensors (HID, fallback AppleSMC).
    func readCelsius() -> Double? {
        lock.lock()
        defer { lock.unlock() }

        if let client = hidClient, let copyServices = hidCopyServices,
           let copyEvent = hidCopyEvent, let getFloat = hidGetFloat, let copyProp = hidCopyProp,
           let services = copyServices(client)?.takeRetainedValue() as? [AnyObject] {
            var dieTemps: [Double] = []
            for svc in services {
                let name = (copyProp(svc, "Product" as CFString)?.takeRetainedValue() as? String) ?? ""
                if name.localizedCaseInsensitiveContains("tcal") { continue }
                guard let ev = copyEvent(svc, 15, 0, 0)?.takeRetainedValue() else { continue }
                let v = getFloat(ev, 15 << 16)
                if v > 15 && v < 118 && (name.contains("tdie") || name.contains("MTR Temp")) {
                    dieTemps.append(v)
                }
            }
            if !dieTemps.isEmpty { return Self.hottestShareMean(dieTemps) }
        }

        if smcConn != 0, !cpuKeys.isEmpty {
            var coreTemps: [Double] = []
            coreTemps.reserveCapacity(cpuKeys.count)
            for meta in cpuKeys {
                if let v = readSMCKeyLocked(meta), v > 15 && v < 118 {
                    coreTemps.append(v)
                }
            }
            if !coreTemps.isEmpty { return Self.hottestShareMean(coreTemps) }
        }
        return nil
    }

    /// Burst-averaged reading: takes `count` readings spaced `spacingMs` apart.
    func readSmoothedCelsius(count: Int = 5, spacingMs: UInt32 = 20) -> Double? {
        var socReadings: [Double] = []
        socReadings.reserveCapacity(count)
        for i in 0..<count {
            if let s = readCelsius() { socReadings.append(s) }
            if i + 1 < count { usleep(spacingMs * 1000) }
        }
        return socReadings.isEmpty ? nil : socReadings.reduce(0, +) / Double(socReadings.count)
    }
}

private func thermalDisplay(_ state: ProcessInfo.ThermalState) -> (name: String, color: NSColor) {
    switch state {
    case .nominal:  return ("Nominal",  glassMint)
    case .fair:     return ("Fair",     .systemYellow)
    case .serious:  return ("Serious",  glassAmber)
    case .critical: return ("Critical", glassRed)
    @unknown default: return ("Unknown", .secondaryLabelColor)
    }
}

// MARK: - Menu-bar coffee glyph (native SF Symbols, MONOCHROME template — state by SHAPE)
enum SleepGlyph {
    case off          // sleeping normally: cup on saucer, no steam
    case awake        // master ON (normal idle-sleep prevented): steaming outline cup
    case lidClosed    // lid-closed ON (AC): steaming filled cup
    case lidArmed     // lid-closed ON (battery, safety net live): steaming filled cup + dot
}

private func makeCupGlyph(_ glyph: SleepGlyph) -> NSImage {
    let weight: NSFont.Weight = (glyph == .off) ? .regular : .semibold
    let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: weight).applying(.init(scale: .medium))
    let name: String
    switch glyph {
    case .off:       name = "cup.and.saucer"
    case .awake:     name = "cup.and.heat.waves"
    case .lidClosed: name = "cup.and.heat.waves.fill"
    case .lidArmed:  name = "cup.and.heat.waves.fill"
    }
    let base = NSImage(systemSymbolName: name, accessibilityDescription: "Sleepless")?
        .withSymbolConfiguration(cfg)
        ?? NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: "Sleepless")
        ?? NSImage()

    // Normalize every glyph to the exact same canvas size so swapping states never
    // resizes the status-bar button (which causes NSPopover to jump on macOS).
    let canvas = NSSize(width: 20, height: 18)
    let composed = NSImage(size: canvas)
    composed.lockFocus()
    let sz = base.size
    let drawRect = NSRect(x: (canvas.width - sz.width) / 2,
                          y: (canvas.height - sz.height) / 2,
                          width: sz.width,
                          height: sz.height)
    base.draw(in: drawRect)
    if glyph == .lidArmed {
        let d: CGFloat = 4.5
        let dot = NSBezierPath(ovalIn: NSRect(x: canvas.width - d - 0.5, y: canvas.height - d - 0.5, width: d, height: d))
        NSColor.black.setFill()
        dot.fill()
    }
    composed.unlockFocus()
    composed.isTemplate = true
    return composed
}

// MARK: - Glass popover
private let brandAccent = NSColor(srgbRed: 0.12, green: 0.5, blue: 1, alpha: 1)
private let brandAccentSoft = NSColor(srgbRed: 0.52, green: 0.92, blue: 1, alpha: 1)
private let glassText = NSColor(srgbRed: 0.8, green: 0.88, blue: 1, alpha: 1)
private let glassMint = NSColor(srgbRed: 0.59, green: 1, blue: 0.85, alpha: 1)
private let glassAmber = NSColor(srgbRed: 1, green: 0.83, blue: 0.56, alpha: 1)
private let glassRed = NSColor(srgbRed: 1, green: 0.65, blue: 0.62, alpha: 1)

private extension NSView {
    var usesGrayGlass: Bool {
        if let root = self as? Backdrop { return root.gray }
        return superview?.usesGrayGlass ?? false
    }

    func refreshGlass() {
        needsDisplay = true
        if let row = self as? SwitchRow { row.updateColors() }
        for child in subviews { child.refreshGlass() }
    }

    // Animate the presentation only. Hit testing and the actual setting change immediately.
    func play(_ keyPath: String, _ values: [CGFloat], duration: Double = 0.32, delay: Double = 0, on target: CALayer? = nil) {
        guard window != nil else { return }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduced && keyPath == "transform.scale" { return }
        wantsLayer = true
        guard let layer = target ?? layer else { return }
        let fade = reduced && keyPath != "opacity"
        let motion = CAKeyframeAnimation(keyPath: fade ? "opacity" : keyPath)
        motion.values = fade ? [0.83, 1] : values
        motion.duration = reduced ? 0.18 : duration
        motion.calculationMode = .cubic
        motion.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        motion.fillMode = .backwards
        layer.add(motion, forKey: motion.keyPath)
    }
}

private final class GlassView: NSVisualEffectView { override var isFlipped: Bool { true } }

private final class Backdrop: NSView {
    var gray = false
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let solid = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let top = gray ? NSColor(white: 0.19, alpha: solid ? 1 : 0.91)
            : NSColor(srgbRed: 0.14, green: 0.24, blue: 0.40, alpha: solid ? 1 : 0.94)
        let base = gray ? NSColor(white: 0.115, alpha: 1)
            : NSColor(srgbRed: 0.055, green: 0.11, blue: 0.21, alpha: 1)
        NSGradient(starting: top, ending: base)?.draw(in: bounds, angle: 78)
    }
}

private final class CardView: NSView {
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.13).cgColor
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.065).cgColor
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }
}

private final class SwitchRow: NSView {
    private let toggle = NSSwitch()
    private let icon = NSImageView()
    private let title: NSTextField
    private var active: Bool?

    init(frame: NSRect, label: String, symbol: String, target: AnyObject, action: Selector) {
        title = NSTextField(labelWithString: label)
        super.init(frame: frame)
        wantsLayer = true
        icon.frame = NSRect(x: 13, y: (bounds.height - 20) / 2, width: 20, height: 20)
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        addSubview(icon)
        title.font = .systemFont(ofSize: 14, weight: .medium)
        title.textColor = .white
        title.frame = NSRect(x: 40, y: (bounds.height - 18) / 2, width: bounds.width - 104, height: 18)
        addSubview(title)
        toggle.target = target
        toggle.action = action
        toggle.setAccessibilityLabel(label)
        let size = toggle.intrinsicContentSize
        toggle.frame = NSRect(x: bounds.width - size.width - 13, y: (bounds.height - size.height) / 2,
                              width: size.width, height: size.height)
        addSubview(toggle)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit.isDescendant(of: toggle) ? hit : self
    }

    override func mouseUp(with event: NSEvent) {
        if toggle.isEnabled && bounds.contains(convert(event.locationInWindow, from: nil)) {
            toggle.performClick(self)
        }
    }

    func update(on: Bool, enabled: Bool) {
        toggle.state = on ? .on : .off
        toggle.isEnabled = enabled
        guard active != on else { return }
        if active != nil {
            icon.play("transform.translation.y", [0, 3.5, -1.5, 0])
            play("opacity", [0.72, 1], duration: 0.2)
        }
        active = on
        updateColors()
    }

    func updateColors() {
        let accent: NSColor = usesGrayGlass ? .white : brandAccentSoft
        icon.contentTintColor = active == true ? accent : .white.withAlphaComponent(0.55)
    }
}

private final class HairlineView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.13).cgColor
    }
}

private final class PillBadge: NSView {
    private let dot = NSView()
    private let label = NSTextField(labelWithString: "")
    private let trailingIcon = NSImageView()
    private var pillColor: NSColor = .secondaryLabelColor
    private var trackingArea: NSTrackingArea?
    private var hoverPopover: NSPopover?

    var hoverTitle: String?
    var hoverMessage: String?

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        addSubview(dot)

        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.isEditable = false
        label.isBordered = false
        label.drawsBackground = false
        addSubview(label)

        trailingIcon.imageScaling = .scaleProportionallyDown
        trailingIcon.isHidden = true
        addSubview(trailingIcon)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func configure(text: String, color: NSColor, showDot: Bool = true, trailingSymbol: String? = nil) {
        guard label.stringValue != text else { return }
        play("transform.translation.y", [0, -2.5, 1, 0])
        pillColor = color
        label.stringValue = text
        label.textColor = color
        label.sizeToFit()
        dot.isHidden = !showDot
        dot.layer?.backgroundColor = color.cgColor

        let hasIcon = trailingSymbol != nil
        if let sym = trailingSymbol {
            let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
            let img = NSImage(systemSymbolName: sym, accessibilityDescription: "Info")?.withSymbolConfiguration(cfg)
            img?.isTemplate = true
            trailingIcon.image = img
            trailingIcon.contentTintColor = color
            trailingIcon.isHidden = false
        } else {
            trailingIcon.isHidden = true
        }

        let padH: CGFloat = 8
        let dotW: CGFloat = showDot ? 6 : 0
        let dotGap: CGFloat = showDot ? 5 : 0
        let iconW: CGFloat = hasIcon ? 12 : 0
        let iconGap: CGFloat = hasIcon ? 4 : 0
        let totalW = padH + dotW + dotGap + ceil(label.frame.width) + iconGap + iconW + padH
        let totalH: CGFloat = 20
        frame.size = NSSize(width: totalW, height: totalH)
        if showDot {
            dot.frame = NSRect(x: padH, y: (totalH - 6) / 2, width: 6, height: 6)
        }
        let labelX = padH + dotW + dotGap
        label.frame = NSRect(x: labelX, y: (totalH - label.frame.height) / 2 - 0.5,
                             width: ceil(label.frame.width), height: label.frame.height)
        if hasIcon {
            trailingIcon.frame = NSRect(x: labelX + ceil(label.frame.width) + iconGap,
                                        y: (totalH - 12) / 2, width: 12, height: 12)
        }
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea { removeTrackingArea(ta) }
        let ta = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(ta)
        trackingArea = ta
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard let msg = hoverMessage, window != nil else { return }
        showHoverPopover(title: hoverTitle, message: msg)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        dismissHoverPopover()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { dismissHoverPopover() }
    }

    func dismissHoverPopover() {
        hoverPopover?.performClose(nil)
        hoverPopover = nil
    }

    private func showHoverPopover(title: String?, message: String) {
        dismissHoverPopover()
        let popW: CGFloat = 258
        let pad: CGFloat = 12
        let textW = popW - pad * 2

        let bodyLabel = NSTextField(wrappingLabelWithString: message)
        bodyLabel.font = .systemFont(ofSize: 11.5)
        bodyLabel.textColor = .secondaryLabelColor
        bodyLabel.maximumNumberOfLines = 0
        bodyLabel.preferredMaxLayoutWidth = textW
        let bodySize = bodyLabel.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude))

        let hasTitle = (title != nil && !title!.isEmpty)
        let titleH: CGFloat = hasTitle ? 18 : 0
        let titleGap: CGFloat = hasTitle ? 5 : 0
        let popH = pad + titleH + titleGap + ceil(bodySize.height) + pad

        let container = GlassView(frame: NSRect(x: 0, y: 0, width: popW, height: popH))
        container.material = .popover
        container.blendingMode = .behindWindow
        container.state = .active

        if let title, !title.isEmpty {
            let warnIcon = NSImageView(frame: NSRect(x: pad, y: pad + 1, width: 14, height: 14))
            let cfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
            let img = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(cfg)
            img?.isTemplate = true
            warnIcon.image = img
            warnIcon.contentTintColor = pillColor
            container.addSubview(warnIcon)

            let tLbl = NSTextField(labelWithString: title)
            tLbl.font = .systemFont(ofSize: 12, weight: .semibold)
            tLbl.textColor = .labelColor
            tLbl.frame = NSRect(x: pad + 19, y: pad, width: textW - 19, height: 16)
            container.addSubview(tLbl)
        }

        bodyLabel.frame = NSRect(x: pad, y: pad + titleH + titleGap, width: textW, height: ceil(bodySize.height))
        container.addSubview(bodyLabel)

        let vc = NSViewController()
        vc.view = container
        let pop = NSPopover()
        pop.behavior = .semitransient
        pop.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        pop.contentSize = NSSize(width: popW, height: popH)
        pop.contentViewController = vc
        pop.show(relativeTo: bounds, of: self, preferredEdge: .maxY)
        hoverPopover = pop
    }

    override func updateLayer() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = pillColor.withAlphaComponent(dark ? 0.16 : 0.12).cgColor
        layer?.borderColor = pillColor.withAlphaComponent(dark ? 0.32 : 0.24).cgColor
        layer?.borderWidth = 0.5
        layer?.cornerRadius = frame.height / 2
    }
}

// Leave tracking, snapping, keyboard navigation and VoiceOver to NSSlider.
private final class SliderCell: NSSliderCell {
    override func drawTickMarks() {}

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let knob = knobRect(flipped: flipped)
        let ticks = numberOfTickMarks
        let left = ticks > 1 ? rectOfTickMark(at: 0).midX : rect.minX + knob.width / 2
        let right = ticks > 1 ? rectOfTickMark(at: ticks - 1).midX : rect.maxX - knob.width / 2
        let track = NSRect(x: left - 2, y: knob.midY - 2.25, width: right - left + 4, height: 4.5)
        let path = NSBezierPath(roundedRect: track, xRadius: 2.25, yRadius: 2.25)
        glassText.withAlphaComponent(0.26).setFill()
        path.fill()
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        let fill = NSRect(x: track.minX, y: track.minY, width: max(0, knob.midX - track.minX), height: track.height)
        if controlView?.usesGrayGlass == true {
            NSGradient(starting: .init(white: 0.62, alpha: 1), ending: .init(white: 0.88, alpha: 1))?.draw(in: fill, angle: 0)
        } else {
            NSGradient(starting: brandAccent, ending: brandAccentSoft)?.draw(in: fill, angle: 0)
        }
        NSColor.white.withAlphaComponent(0.56).setFill()
        for i in 0..<ticks {
            let x = rectOfTickMark(at: i).midX
            NSBezierPath(ovalIn: NSRect(x: x - 1.65, y: knob.midY - 1.65, width: 3.3, height: 3.3)).fill()
        }
        NSGraphicsContext.restoreGraphicsState()

        if let slider = controlView as? MarkedSlider, let fraction = slider.markerFraction {
            let x = left + CGFloat(min(max(fraction, 0), 1)) * (right - left)
            let marker = NSRect(x: x - 1.5, y: knob.midY - 5.5, width: 3, height: 11)
            slider.markerColor.setFill()
            NSBezierPath(roundedRect: marker, xRadius: 1.5, yRadius: 1.5).fill()
        }
    }

    override func drawKnob(_ knobRect: NSRect) {
        let r: CGFloat = isHighlighted ? 8.5 : 7
        let x = min(max(r, knobRect.midX), (controlView?.bounds.width ?? knobRect.maxX) - r)
        let rect = NSRect(x: x - r, y: knobRect.midY - r, width: 2 * r, height: 2 * r)
        let knob = NSBezierPath(ovalIn: rect)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = isHighlighted ? 6 : 3
        shadow.shadowColor = isHighlighted ? brandAccentSoft : .black.withAlphaComponent(0.42)
        shadow.set()
        NSColor.white.setFill()
        knob.fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}

private final class MarkedSlider: NSSlider {
    var markerFraction: Double? { didSet { needsDisplay = true } }
    var markerColor: NSColor = .systemGreen { didSet { needsDisplay = true } }
    private var captions: [NSButton] = []
    private var selected: Int?
    private let ripple = CALayer()

    func addCaptions(_ titles: [String], in card: NSView) {
        wantsLayer = true
        ripple.bounds.size = NSSize(width: 18, height: 18)
        ripple.cornerRadius = 9
        ripple.borderWidth = 1
        ripple.borderColor = brandAccentSoft.cgColor
        ripple.opacity = 0
        layer?.addSublayer(ripple)
        for (i, title) in titles.enumerated() {
            let label = NSButton(title: title, target: self, action: #selector(selectCaption(_:)))
            label.isBordered = false
            label.tag = Int((minValue + Double(i) * (maxValue - minValue) / Double(titles.count - 1)).rounded())
            label.font = .systemFont(ofSize: 11, weight: .semibold)
            label.setAccessibilityLabel("\(accessibilityLabel() ?? "") \(title)")
            label.sizeToFit()
            let width = max(32, label.frame.width + 8)
            let x: CGFloat
            if i == 0 {
                x = frame.minX + label.frame.width / 2
            } else if i == titles.count - 1 {
                x = frame.maxX - label.frame.width / 2
            } else {
                x = frame.minX + rectOfTickMark(at: i).midX
            }
            label.frame = NSRect(x: (x - width / 2).rounded(), y: frame.maxY - 1, width: width, height: 17)
            card.addSubview(label)
            captions.append(label)
        }
    }

    @objc private func selectCaption(_ sender: NSButton) {
        guard isEnabled else { return }
        doubleValue = Double(sender.tag)
        sendAction(action, to: target)
    }

    func displayValue(_ text: String, on label: NSTextField?) {
        label?.stringValue = text
        setAccessibilityValueDescription(text)
        let index = Int(doubleValue.rounded())
        guard index != selected else { return }
        if selected != nil, let cell = cell as? NSSliderCell, window != nil {
            label?.play("transform.translation.y", [0, -2.5, 0.8, 0], duration: 0.23)
            let knob = cell.knobRect(flipped: isFlipped)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ripple.position = NSPoint(x: knob.midX, y: knob.midY)
            CATransaction.commit()
            play("transform.scale", [0.85, 1.3, 1.7], on: ripple)
            play("opacity", [0.85, 0.35, 0], on: ripple)
        }
        selected = index
        for caption in captions {
            let active = caption.tag == index
            caption.contentTintColor = active ? .white : glassText
            caption.font = .systemFont(ofSize: 11, weight: active ? .semibold : .regular)
        }
    }
}

private func fractionalStopIndex(for value: Double, numericStops: [Int]) -> Double {
    guard !numericStops.isEmpty else { return 0 }
    if value <= Double(numericStops.first!) { return 0 }
    if value >= Double(numericStops.last!) { return Double(numericStops.count - 1) + 0.25 }
    for i in 0..<(numericStops.count - 1) {
        let a = Double(numericStops[i])
        let b = Double(numericStops[i + 1])
        if value >= a && value <= b {
            return Double(i) + (value - a) / max(b - a, 0.001)
        }
    }
    return Double(numericStops.count - 1)
}

// MARK: - 30-minute temperature and CPU history
private final class ThermalGraphView: NSView {
    private var samples: [ThermalSample] = []
    private var cutoffTempC = thermalDefaultTemp
    private let reading = NSTextField(labelWithString: "")
    private let cpuReading = NSTextField(labelWithString: "")
    private let cpuColor = NSColor(srgbRed: 0.76, green: 0.70, blue: 1, alpha: 1)

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(reading)
        addSubview(cpuReading)
        cpuReading.toolTip = "CPU usage across all cores"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private var rowHeight: CGFloat { (bounds.height - 22) / 2 }

    func update(samples: [ThermalSample], cutoff: Int, liveState: ProcessInfo.ThermalState) {
        let start = Date().addingTimeInterval(-thermalHistoryWindow)
        self.samples = samples.filter { $0.date >= start }
        cutoffTempC = cutoff
        let live = samples.last?.isFresh == true ? samples.last : nil
        let (name, color) = thermalDisplay(liveState)

        func header(_ field: NSTextField, _ value: Double?, unit: String, title: String, top: CGFloat) {
            let number = value.map { String(format: "%.0f", $0) } ?? "—"
            let text = NSMutableAttributedString(string: number, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 22, weight: .medium),
                .foregroundColor: NSColor.white
            ])
            if value != nil {
                text.append(NSAttributedString(string: unit, attributes: [
                    .font: NSFont.systemFont(ofSize: 15, weight: .medium), .foregroundColor: NSColor.white
                ]))
            }
            text.append(NSAttributedString(string: "  \(title)", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: glassText
            ]))
            if field === reading {
                text.append(NSAttributedString(string: "  ·  \(name)", attributes: [
                    .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: color
                ]))
            }
            field.attributedStringValue = text
            field.sizeToFit()
            field.setFrameOrigin(NSPoint(x: 11, y: top - 33))
        }
        header(reading, live?.tempC, unit: "°C", title: "SoC", top: bounds.height)
        header(cpuReading, live?.cpuPercent, unit: "%", title: "CPU usage", top: bounds.height - rowHeight)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let start = Date().addingTimeInterval(-thermalHistoryWindow)
        let left: CGFloat = 44
        let right = bounds.width - 15
        func xFor(_ date: Date) -> CGFloat {
            let fraction = date.timeIntervalSince(start) / thermalHistoryWindow
            return left + min(max(fraction, 0), 1) * (right - left)
        }

        let legend: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11), .foregroundColor: glassText.withAlphaComponent(0.82)
        ]
        let axis: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular),
            .foregroundColor: glassText.withAlphaComponent(0.76)
        ]
        func plot(_ key: KeyPath<ThermalSample, Double?>, top: CGFloat, color: NSColor, unit: String) {
            let isTemp = key == \.tempC
            let values = samples.compactMap { $0[keyPath: key] }
            let peak = values.max()
            if let peak, values.count > 1 {
                let label = (String(format: "Peak %.0f", peak) + unit) as NSString
                label.draw(at: NSPoint(x: right - label.size(withAttributes: legend).width, y: top - 28),
                           withAttributes: legend)
            }

            var low = 0.0, high = 100.0
            if isTemp {
                let limit = cutoffTempC > 0 ? Double(cutoffTempC) : peak ?? 85
                low = max(0, floor((min(values.min() ?? 40, limit) - 2) / 5) * 5)
                high = max(low + 10, limit, ceil(((peak ?? 0) + 2) / 5) * 5)
            }
            let bottom = top - rowHeight + (isTemp ? 9 : 5)
            func yFor(_ value: Double) -> CGFloat {
                bottom + (value - low) / (high - low) * (top - 42 - bottom)
            }
            for value in [low, high] {
                let y = yFor(value)
                let label = "\(Int(value))\(isTemp ? "°" : "%")" as NSString
                label.draw(at: NSPoint(x: left - 6 - label.size(withAttributes: axis).width, y: y - 6),
                           withAttributes: axis)
                NSColor.white.withAlphaComponent(0.11).setFill()
                NSRect(x: left, y: y, width: right - left, height: 0.5).fill()
            }

            if isTemp && cutoffTempC > 0 {
                let line = NSBezierPath()
                let y = yFor(Double(cutoffTempC))
                line.move(to: NSPoint(x: left, y: y))
                line.line(to: NSPoint(x: right, y: y))
                line.setLineDash([4, 4], count: 2, phase: 0)
                thermalCutoffRisk(cutoffTempC).color.withAlphaComponent(0.75).setStroke()
                line.stroke()
            }

            // Don't join the two sides of a missing reading or a sleep interval.
            var points: [NSPoint] = []
            func strokeSegment() {
                guard points.count > 1, let first = points.first, let last = points.last else { return }
                let line = NSBezierPath()
                line.move(to: first)
                for point in points.dropFirst() { line.line(to: point) }
                let area = line.copy() as! NSBezierPath
                area.line(to: NSPoint(x: last.x, y: bottom))
                area.line(to: NSPoint(x: first.x, y: bottom))
                area.close()
                NSGradient(starting: color.withAlphaComponent(0.26), ending: color.withAlphaComponent(0.01))?
                    .draw(in: area, angle: -90)
                color.setStroke()
                line.lineWidth = 1.65
                line.lineJoinStyle = .round
                line.lineCapStyle = .round
                line.stroke()
            }

            for (i, sample) in samples.enumerated() {
                let value = sample[keyPath: key]
                if value == nil || (i > 0 && sample.date.timeIntervalSince(samples[i - 1].date) > 2 * thermalSampleInterval) {
                    strokeSegment()
                    points.removeAll(keepingCapacity: true)
                }
                let x = xFor(sample.date)
                if let value { points.append(NSPoint(x: x, y: yFor(value))) }
                if isTemp {
                    let end = sample.date.addingTimeInterval(thermalSampleInterval)
                    let next = i + 1 < samples.count ? min(end, samples[i + 1].date) : end
                    thermalDisplay(sample.state).color.withAlphaComponent(0.6).setFill()
                    NSRect(x: x.rounded(), y: bottom - 6, width: max(xFor(next).rounded() - x.rounded(), 1), height: 2).fill()
                }
            }
            strokeSegment()
            if samples.last?.isFresh == true, let last = points.last {
                color.withAlphaComponent(0.2).setFill()
                NSBezierPath(ovalIn: NSRect(x: last.x - 5.5, y: last.y - 5.5, width: 11, height: 11)).fill()
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: last.x - 2.5, y: last.y - 2.5, width: 5, height: 5)).fill()
            }
        }

        plot(\.tempC, top: bounds.height, color: brandAccentSoft, unit: "°C")
        plot(\.cpuPercent, top: bounds.height - rowHeight, color: cpuColor, unit: "%")
        ("30 min ago" as NSString).draw(at: NSPoint(x: left, y: 6), withAttributes: legend)
        let now = "Now" as NSString
        now.draw(at: NSPoint(x: right - now.size(withAttributes: legend).width, y: 6), withAttributes: legend)
    }
}

// MARK: - AppDelegate
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var thermalSampleTimer: Timer?
    private var leaseTimer: Timer?
    private var watchdog: Process?
    private var pendingStop: String?
    private var thermalObserver: NSObjectProtocol?
    private var signalSources: [DispatchSourceSignal] = []
    private let thermalSensor = ThermalSensor()
    private var thermalHistory: [ThermalSample] = []
    private var previousCPUTicks = cpuTicks()
    private var ownsLidDisable = false       // true when THIS process enabled pmset disablesleep

    private let offGlyph = makeCupGlyph(.off)
    private let awakeGlyph = makeCupGlyph(.awake)
    private let lidClosedGlyph = makeCupGlyph(.lidClosed)
    private let lidArmedGlyph = makeCupGlyph(.lidArmed)

    // Popover UI
    private let popover = NSPopover()
    private var headerMark: NSImageView!
    private var headerStatus: NSTextField!
    private var countdownLabel: NSTextField!
    private var masterSwitch: SwitchRow!
    private var lidSwitch: SwitchRow!
    private var settingsButton: NSButton!
    private var settings: CardView!

    // Unified slider controls
    private var timerSlider: MarkedSlider!
    private var timerValueLabel: NSTextField!

    private var floorSlider: MarkedSlider!
    private var floorValueLabel: NSTextField!

    private var thermalSlider: MarkedSlider!
    private var thermalLiveBadge: PillBadge!
    private var thermalValueLabel: NSTextField!
    private var thermalStateSlider: MarkedSlider!
    private var thermalStateValueLabel: NSTextField!
    private var thermalGraph: ThermalGraphView!

    private var loginSwitch: NSSwitch!
    private var clickMonitor: Any?

    // State
    private var masterOn = true              // default ON: prevents idle sleep in normal state
    private var lidClosedOn = false          // opt-in: pmset disablesleep (true system state)
    private var sleepAssertionID: IOPMAssertionID = 0
    private var hasSleepAssertion = false

    private var batteryFloorPercent = floorDefault
    private var thermalCutoffTempC = thermalDefaultTemp      // 0 = Off, else 60...95 °C
    private var thermalStateCutoff = thermalStateDefault     // 0 = Off, else 1(Fair)...3(Critical)
    private var userForcedOn = false         // honors deliberate turn-on over LPM auto-off (battery/thermal still win)

    // Auto-off timer (in-memory; dies on quit, never survives a reboot)
    private var autoOffMinutes = 0
    private var keepAwakeTimer: Timer?
    private var countdownTicker: Timer?
    private var timerEndDate: Date?

    private let popoverWidth: CGFloat = 336
    private var availableHeight: CGFloat = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        batteryFloorPercent = min(max((UserDefaults.standard.object(forKey: floorKey) as? Int) ?? floorDefault, floorMin), floorMax)
        if let saved = UserDefaults.standard.object(forKey: thermalKey) as? Int,
           thermalStopTemps.contains(saved) {
            thermalCutoffTempC = saved
        }
        if let savedState = UserDefaults.standard.object(forKey: thermalStateKey) as? Int,
           thermalStateStops.contains(savedState) {
            thermalStateCutoff = savedState
        }

        // Fixed length prevents the status item from resizing when the cup glyph swaps,
        // which otherwise causes an open NSPopover to jump horizontally.
        statusItem = NSStatusBar.system.statusItem(withLength: 26)
        if let button = statusItem.button {
            button.wantsLayer = true
            button.image = awakeGlyph
            button.action = #selector(statusClicked)
            button.target = self
        }
        popover.behavior = .applicationDefined

        // Default ON: prevent idle sleep immediately on launch (unless fail-closed guard blocks it).
        installSignalHandlers()
        recordThermalSample()
        if safetyBlockReason() == nil {
            setIdleAssertion(true)
        } else {
            setIdleAssertion(false)
        }

        refresh()   // sync lid-closed state + enforce safety nets on launch
        timer = Timer.scheduledTimer(timeInterval: pollInterval, target: self,
                                     selector: #selector(poll), userInfo: nil, repeats: true)
        thermalSampleTimer = Timer.scheduledTimer(timeInterval: thermalSampleInterval, target: self,
                                                  selector: #selector(sampleThermalTick), userInfo: nil, repeats: true)
        _ = ProcessInfo.processInfo.thermalState
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // A blocked sensor must not delay a macOS thermal-state stop.
                if self.anyAwake { self.enforceSafetyNets() }
                self.sampleThermalTick()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        releaseOwnedSleepOnExit()
    }

    // MARK: - Crash Safety: Signal Handlers + Detached 2-Minute Lease Watchdog
    private var leaseFileURL: URL?

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                self?.releaseOwnedSleepOnExit()
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    private func releaseOwnedSleepOnExit() {
        setIdleAssertion(false)
        if ownsLidDisable && !restoreLidSleep() {
            NSLog("Sleepless: lid restore unconfirmed on exit, leaving watchdog active")
        }
    }

    private func writeLeaseTimestamp(to url: URL) throws {
        let ts = "\(Int(Date().timeIntervalSince1970))\n"
        try ts.write(to: url, atomically: true, encoding: .utf8)
    }

    private func startLeaseWatchdog() -> Bool {
        guard let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return false }
        let dir = cache.appendingPathComponent("Sleepless", isDirectory: true)
        // A previous child can still be asleep when the user turns lid mode back on.
        let lease = dir.appendingPathComponent("lid-lease-\(UUID().uuidString)")
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        PID="$1"; LEASE="$2"; MAX_AGE=\(leaseMaxAgeSeconds)
        while [ -f "$LEASE" ]; do
          NOW=$(/bin/date +%s)
          TS=$(/bin/cat "$LEASE" 2>/dev/null)
          case "$TS" in ''|*[!0-9]*) TS=0 ;; esac
          if ! /bin/kill -0 "$PID" 2>/dev/null || [ "$TS" -gt "$NOW" ] || [ $((NOW - TS)) -ge "$MAX_AGE" ]; then
            while [ -f "$LEASE" ]; do
              /usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0 >/dev/null 2>&1
              if REPORT=$(/usr/bin/pmset -g) && printf '%s\\n' "$REPORT" | /usr/bin/awk '
                tolower($1) == "sleepdisabled" { seen=1; off=(NF==2 && $2=="0") }
                /^System-wide power settings:/ { header=1 }
                /^Currently in use:/ { current=1 }
                $1 == "sleep" && $2 ~ /^[0-9]+$/ { sleep=1 }
                END { exit !(seen ? off : header && current && sleep) }'; then
                /bin/rm -f "$LEASE"
                exit 0
              fi
              /bin/sleep 30
            done
            exit 0
          fi
          /bin/sleep 5
        done
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script, "sleepless-watchdog", "\(pid)", lease.path]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try writeLeaseTimestamp(to: lease)
            try proc.run()
        } catch {
            try? FileManager.default.removeItem(at: lease)
            NSLog("Sleepless: failed to start watchdog: %@", error.localizedDescription)
            return false
        }
        leaseFileURL = lease
        watchdog = proc
        leaseTimer = Timer.scheduledTimer(timeInterval: leaseRefreshInterval, target: self,
                                          selector: #selector(refreshLeaseTick), userInfo: nil, repeats: true)
        return true
    }

    @objc private func refreshLeaseTick() {
        guard ownsLidDisable, pendingStop == nil else { return }
        if let lease = leaseFileURL, watchdog?.isRunning == true,
           FileManager.default.fileExists(atPath: lease.path), !thermalSampleStale,
           (try? writeLeaseTimestamp(to: lease)) != nil { return }
        turnEverythingOff(reason: "Lid safety check failed.")
    }

    private func stopLeaseWatchdog() {
        ownsLidDisable = false
        leaseTimer?.invalidate(); leaseTimer = nil
        if let leaseFileURL { try? FileManager.default.removeItem(at: leaseFileURL) }
        leaseFileURL = nil
        watchdog = nil
    }

    // MARK: - Popover UI
    private func makeContentController(maxHeight: CGFloat) -> NSViewController {
        availableHeight = maxHeight
        let w = popoverWidth
        let pad: CGFloat = 14
        let contentW = w - pad * 2
        let ci: CGFloat = 13
        let cw = contentW - ci * 2
        let compact = maxHeight < 758
        let headerH: CGFloat = compact ? 38 : 44
        let rowH: CGFloat = compact ? 36 : 40
        let sliderH: CGFloat = compact ? 64 : 72
        let gap: CGFloat = compact ? 6 : 10
        let graphH: CGFloat = compact ? 166 : 190
        let footerH: CGFloat = compact ? 36 : 44
        let root = Backdrop(frame: NSRect(x: 0, y: 0, width: w, height: 0))
        root.gray = UserDefaults.standard.object(forKey: grayGlassKey) as? Bool ?? false
        root.wantsLayer = true
        root.appearance = NSAppearance(named: .darkAqua)

        headerMark = NSImageView(frame: NSRect(x: pad + 4, y: headerH / 2 - 10, width: 20, height: 20))
        headerMark.contentTintColor = .white
        root.addSubview(headerMark)
        let title = makeLabel("Sleepless", font: .systemFont(ofSize: 16, weight: .semibold), color: .white)
        title.frame = NSRect(x: pad + 29, y: headerH / 2 - 10, width: 130, height: 21)
        root.addSubview(title)
        headerStatus = makeLabel("", font: .systemFont(ofSize: 12, weight: .medium), color: .white)
        headerStatus.frame.origin.y = headerH / 2 - 11
        root.addSubview(headerStatus)
        countdownLabel = makeLabel("", font: .monospacedDigitSystemFont(ofSize: 12, weight: .medium), color: brandAccentSoft)
        countdownLabel.frame = NSRect(x: 136, y: headerH / 2 - 8, width: 110, height: 17)
        countdownLabel.alignment = .right
        countdownLabel.setAccessibilityLabel("Auto-off countdown")
        root.addSubview(countdownLabel)

        var y = headerH
        func makeCard(height: CGFloat) -> CardView {
            let card = CardView(frame: NSRect(x: pad, y: y, width: contentW, height: height))
            root.addSubview(card)
            y += height + gap
            return card
        }

        func divider(_ card: CardView, at y: CGFloat) {
            let line = HairlineView(frame: NSRect(x: ci, y: y, width: cw, height: 0.5))
            line.wantsLayer = true
            card.addSubview(line)
        }

        let switches = makeCard(height: 2 * rowH)
        masterSwitch = SwitchRow(frame: NSRect(x: 0, y: 0, width: contentW, height: rowH),
                                 label: "Keep Mac awake", symbol: "bolt.fill",
                                 target: self, action: #selector(masterSwitchToggled(_:)))
        lidSwitch = SwitchRow(frame: NSRect(x: 0, y: rowH, width: contentW, height: rowH),
                              label: "Allow lid closed", symbol: "macbook",
                              target: self, action: #selector(lidSwitchToggled(_:)))
        switches.addSubview(masterSwitch)
        switches.addSubview(lidSwitch)
        divider(switches, at: rowH)

        let history = makeCard(height: graphH)
        thermalGraph = ThermalGraphView(frame: history.bounds)
        history.addSubview(thermalGraph)

        let footerY = y - gap + footerH / 2
        settingsButton = NSButton(title: "Settings", target: self, action: #selector(toggleSettings))
        settingsButton.isBordered = false
        settingsButton.font = .systemFont(ofSize: 13, weight: .medium)
        settingsButton.contentTintColor = .white
        settingsButton.imagePosition = .imageTrailing
        settingsButton.frame = NSRect(x: pad, y: footerY - 14, width: 84, height: 28)
        root.addSubview(settingsButton)

        thermalLiveBadge = PillBadge(frame: NSRect(x: 0, y: footerY - 10, width: 0, height: 20))
        thermalLiveBadge.hoverMessage = "Thermal cutoffs are a best-effort safety net, not a guarantee. Keeping your Mac awake—especially with the lid closed—can trap heat and wear the battery or display. You are responsible for ventilation, never running lid-closed in a bag or on soft surfaces, and choosing safe limits."
        root.addSubview(thermalLiveBadge)

        y = footerY + footerH / 2
        let appearanceY = 4 * sliderH + footerH / 2
        let loginY = appearanceY + footerH
        let card = makeCard(height: 4 * sliderH + 2 * footerH)
        settings = card
        func slider(_ text: String, row: Int, value: Int, range: ClosedRange<Int>, snapped: Bool = true,
                    captions: [String], action: Selector) -> (MarkedSlider, NSTextField) {
            let top = CGFloat(row) * sliderH + (sliderH - 58) / 2
            let label = makeLabel(text, font: .systemFont(ofSize: 13, weight: .medium), color: .white)
            label.frame = NSRect(x: ci - 1, y: top, width: cw - 99, height: 18)
            card.addSubview(label)
            let output = makeLabel("", font: .monospacedDigitSystemFont(ofSize: 13, weight: .semibold), color: .white)
            output.alignment = .right
            output.frame = NSRect(x: contentW - ci - 98, y: top, width: 99, height: 18)
            card.addSubview(output)
            let slider = MarkedSlider(frame: NSRect(x: ci, y: top + 20, width: cw, height: 24))
            slider.cell = SliderCell()
            slider.controlSize = .small
            slider.minValue = Double(range.lowerBound)
            slider.maxValue = Double(range.upperBound)
            slider.doubleValue = Double(value)
            if snapped {
                slider.numberOfTickMarks = range.count
                slider.allowsTickMarkValuesOnly = true
            }
            slider.isContinuous = true
            slider.target = self
            slider.action = action
            slider.setAccessibilityLabel(text)
            card.addSubview(slider)
            slider.addCaptions(captions, in: card)
            return (slider, output)
        }

        (timerSlider, timerValueLabel) = slider("Auto-off timer", row: 0,
            value: timerStopMinutes.firstIndex(of: autoOffMinutes) ?? 0, range: 0...(timerStopMinutes.count - 1),
            captions: timerStopLabels, action: #selector(timerSliderChanged(_:)))
        (floorSlider, floorValueLabel) = slider("Low battery cutoff", row: 1,
            value: batteryFloorPercent, range: floorMin...floorMax, snapped: false,
            captions: ["\(floorMin)%", "\(floorMax)%"], action: #selector(floorSliderChanged(_:)))
        (thermalSlider, thermalValueLabel) = slider("SoC limit", row: 2,
            value: thermalStopTemps.firstIndex(of: thermalCutoffTempC) ?? 4, range: 0...(thermalStopTemps.count - 1),
            captions: ["\(thermalStopTemps[0])°C", "Off"], action: #selector(thermalSliderChanged(_:)))
        (thermalStateSlider, thermalStateValueLabel) = slider("macOS thermal state", row: 3,
            value: thermalStateStops.firstIndex(of: thermalStateCutoff) ?? 1, range: 0...(thermalStateStops.count - 1),
            captions: thermalStateStops.map { thermalStateStopDisplay($0).label }, action: #selector(thermalStateSliderChanged(_:)))
        for row in 1...4 { divider(settings, at: CGFloat(row) * sliderH) }

        let appearance = makeLabel("Appearance", font: .systemFont(ofSize: 13), color: glassText)
        appearance.frame = NSRect(x: ci - 1, y: appearanceY - 9, width: 100, height: 18)
        settings.addSubview(appearance)
        let loginLabel = makeLabel("Launch at login", font: .systemFont(ofSize: 13), color: glassText)
        loginLabel.frame = NSRect(x: ci - 1, y: loginY - 9, width: 100, height: 18)
        settings.addSubview(loginLabel)
        loginSwitch = NSSwitch()
        loginSwitch.controlSize = .small
        loginSwitch.target = self
        loginSwitch.action = #selector(loginToggled(_:))
        loginSwitch.setAccessibilityLabel(loginLabel.stringValue)
        let size = loginSwitch.intrinsicContentSize
        loginSwitch.frame = NSRect(x: ci + 103, y: loginY - size.height / 2, width: size.width, height: size.height)
        settings.addSubview(loginSwitch)

        let style = NSSegmentedControl(labels: ["Blue", "Gray"], trackingMode: .selectOne,
                                       target: self, action: #selector(styleChanged(_:)))
        style.controlSize = .small
        style.segmentDistribution = .fillEqually
        style.selectedSegment = root.gray ? 1 : 0
        style.setAccessibilityLabel("Glass appearance")
        style.setToolTip("Blue glass", forSegment: 0)
        style.setToolTip("Neutral gray glass", forSegment: 1)
        style.frame = NSRect(x: contentW - ci - 108, y: appearanceY - 11, width: 108, height: 22)
        settings.addSubview(style)

        let quit = NSButton(title: "Quit", target: self, action: #selector(quit))
        quit.isBordered = false
        quit.font = .systemFont(ofSize: 13, weight: .medium)
        quit.contentTintColor = glassText
        quit.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        quit.imagePosition = .imageLeading
        quit.frame = NSRect(x: contentW - ci - 54, y: loginY - 13, width: 58, height: 26)
        settings.addSubview(quit)

        settings.isHidden = true
        root.frame.size.height = settings.frame.minY
        settingsButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
        settingsButton.setAccessibilityExpanded(false)
        let vc = NSViewController()
        if settings.frame.maxY + pad > maxHeight {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: w, height: min(root.frame.height, maxHeight)))
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.scrollerStyle = .overlay
            scroll.documentView = root
            vc.view = scroll
        } else {
            vc.view = root
        }
        return vc
    }

    @objc private func toggleSettings() {
        guard let root = settings.superview else { return }
        let expanded = settings.isHidden
        settings.isHidden = !expanded
        settingsButton.image = NSImage(systemSymbolName: expanded ? "chevron.up" : "chevron.down", accessibilityDescription: nil)
        settingsButton.setAccessibilityExpanded(expanded)
        let height = expanded ? settings.frame.maxY + settings.frame.minX : settings.frame.minY
        root.frame.size.height = height
        popover.contentSize = NSSize(width: popoverWidth, height: min(height, availableHeight))
        root.scroll(.zero)
        if expanded { settings.play("opacity", [0, 1], duration: 0.16, delay: 0.04) }
    }

    private func makeLabel(_ s: String, font: NSFont, color: NSColor) -> NSTextField {
        let t = NSTextField(labelWithString: s)
        t.font = font
        t.textColor = color
        t.isEditable = false
        t.isBordered = false
        t.drawsBackground = false
        return t
    }

    @objc private func styleChanged(_ sender: NSSegmentedControl) {
        guard let root = settings.superview as? Backdrop else { return }
        let gray = sender.selectedSegment == 1
        guard gray != root.gray else { return }
        root.gray = gray
        UserDefaults.standard.set(gray, forKey: grayGlassKey)
        root.refreshGlass()
        root.play("opacity", [0.86, 1], duration: 0.18)
    }

    // MARK: - Popover lifecycle
    @objc private func statusClicked() {
        if popover.isShown { closePopover() } else { openPopover() }
    }

    private func openPopover() {
        guard let button = statusItem.button else { return }
        let screen = button.window?.screen ?? NSScreen.main
        let height = (screen?.visibleFrame.height ?? 700) - 26
        if availableHeight != height {
            let controller = makeContentController(maxHeight: height)
            popover.contentViewController = controller
            popover.contentSize = controller.view.frame.size
        } else if !settings.isHidden {
            toggleSettings()
        }
        refresh()
        loginSwitch.state = loginItemEnabled() ? .on : .off
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        let view = popover.contentViewController?.view
        view?.window?.makeKey()
        let root = (view as? NSScrollView)?.documentView ?? view
        root?.scroll(.zero)
        if keepAwakeTimer != nil { startCountdownTicker() }
        updateTimerLabels()
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.closePopover()
        }
    }

    private func closePopover() {
        thermalLiveBadge?.dismissHoverPopover()
        popover.performClose(nil)
        countdownTicker?.invalidate(); countdownTicker = nil
        if let monitor = clickMonitor { NSEvent.removeMonitor(monitor); clickMonitor = nil }
    }

    // MARK: - IOKit Idle Sleep Assertion (Master toggle — no root needed)
    private func setIdleAssertion(_ on: Bool) {
        if on {
            guard !hasSleepAssertion else { masterOn = true; return }
            let reason = "Sleepless keeping Mac awake" as CFString
            let type = kIOPMAssertionTypePreventUserIdleSystemSleep as CFString
            let kr = IOPMAssertionCreateWithName(type, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &sleepAssertionID)
            if kr == kIOReturnSuccess {
                hasSleepAssertion = true
                masterOn = true
            } else {
                NSLog("Sleepless: IOPMAssertionCreateWithName failed: %d", kr)
                masterOn = false
            }
        } else {
            if hasSleepAssertion {
                let result = IOPMAssertionRelease(sleepAssertionID)
                guard result == kIOReturnSuccess else {
                    NSLog("Sleepless: IOPMAssertionRelease failed: %d", result)
                    return
                }
                sleepAssertionID = 0
                hasSleepAssertion = false
            }
            masterOn = false
        }
    }

    // MARK: - Toggle Actions
    @objc private func masterSwitchToggled(_ sender: NSSwitch) {
        let wantOn = sender.state == .on
        if wantOn {
            // Fail-closed pre-start guard: refuse to turn on if thermal or battery limit is already tripped.
            if let reason = safetyBlockReason() {
                sender.state = .off
                notify("Can't stay awake: \(reason)")
                return
            }
            UserDefaults.standard.removeObject(forKey: lastStopKey)
            setIdleAssertion(true)
            userForcedOn = true
            refresh()
            if anyAwake, autoOffMinutes > 0 { startKeepAwakeTimer(minutes: autoOffMinutes) }
        } else {
            turnEverythingOff()
        }
    }

    @objc private func lidSwitchToggled(_ sender: NSSwitch) {
        if performLidToggle(wantOn: sender.state == .on) {
            sender.state = .off
        }
    }

    @discardableResult
    private func performLidToggle(wantOn: Bool) -> Bool {
        if wantOn {
            var triedSetup = false
            while true {
                if let reason = safetyBlockReason() {
                    notify("Can't keep awake with lid closed: \(reason)")
                    return true
                }
                guard startLeaseWatchdog() else {
                    notify("Couldn't start the lid watchdog. Lid mode stays off.")
                    return true
                }
                let result = setDisableSleep(true)
                if result == .ok { break }
                if case .failed = result, readSleepDisabled() != false {
                    ownsLidDisable = true
                    turnEverythingOff(reason: "Couldn't confirm lid mode.")
                    return false
                }
                stopLeaseWatchdog()
                guard result == .grantMissing, !triedSetup, installGrantViaAuth() else {
                    notify("Couldn't keep awake with lid closed. Check the permission.")
                    return true
                }
                triedSetup = true
                recordThermalSample()
            }
            UserDefaults.standard.removeObject(forKey: lastStopKey)
            ownsLidDisable = true
            guard watchdog?.isRunning == true, readSleepDisabled() == true else {
                turnEverythingOff(reason: "Couldn't confirm lid mode.")
                return false
            }
            setIdleAssertion(true)
            userForcedOn = true
        } else if !restoreLidSleep() {
            turnEverythingOff(reason: "Couldn't release lid mode.")
            return false
        }
        refresh()
        if anyAwake, autoOffMinutes > 0, keepAwakeTimer == nil {
            startKeepAwakeTimer(minutes: autoOffMinutes)
        }
        return false
    }

    private var anyAwake: Bool { masterOn || lidClosedOn }

    private func restoreLidSleep() -> Bool {
        let result = setDisableSleep(false)
        // The watchdog may have restored sleep even if our own command failed.
        guard readSleepDisabled() == false else {
            NSLog("Sleepless: lid restore unconfirmed (%@)", String(describing: result))
            return false
        }
        stopLeaseWatchdog()
        return true
    }

    private func turnEverythingOff(reason: String? = nil) {
        let retrying = pendingStop != nil
        let cause = pendingStop ?? reason ?? ""
        setIdleAssertion(false)
        let needsRestore = ownsLidDisable || lidClosedOn || readSleepDisabled() == true
        let lidPending = needsRestore && !restoreLidSleep()
        userForcedOn = false
        cancelKeepAwakeTimer()
        pendingStop = hasSleepAssertion || lidPending ? cause : nil
        applyUI(lidOn: lidPending)
        if pendingStop != nil {
            if !retrying { notify("Sleepless couldn't turn off. Retrying. Keep the lid open.") }
        } else if !cause.isEmpty || retrying {
            let msg = cause.isEmpty ? "Sleepless turned off." : "\(cause) Sleepless turned off."
            UserDefaults.standard.set(msg, forKey: lastStopKey)
            notify(msg)
        }
    }

    // MARK: - One-time Native Auth Grant (unchanged security model)
    @discardableResult
    private func installGrantViaAuth() -> Bool {
        let intro = NSAlert()
        intro.alertStyle = .informational
        intro.messageText = "Enable keeping your Mac awake with lid closed"
        intro.informativeText = "Sleepless flips a protected macOS setting (pmset disablesleep), so it needs your permission once. macOS will ask you to authenticate (Touch ID or your password). After that the switch works instantly, with no more prompts."
        intro.addButton(withTitle: "Enable")
        intro.addButton(withTitle: "Not now")
        NSApp.activate(ignoringOtherApps: true)
        guard intro.runModal() == .alertFirstButtonReturn else { return false }

        guard let res = Bundle.main.resourcePath else { return false }
        let grant = res + "/grant.sh"
        let shellCmd = "SLEEPLESS_USER='\(NSUserName())' /bin/bash '\(grant)' --yes"
        let escaped = shellCmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let osa = "do shell script \"\(escaped)\" with administrator privileges"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", osa]
        proc.standardOutput = Pipe(); proc.standardError = Pipe()
        do { try proc.run(); proc.waitUntilExit() }
        catch { notify("Couldn't start the one-time setup."); return false }
        if proc.terminationStatus == 0 { return true }
        if proc.terminationStatus != 128 {
            notify("Setup didn't complete. Try again, or run grant.sh from the app bundle.")
        }
        return false
    }

    private func pulseStatusItem() {
        guard let b = statusItem.button, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        b.wantsLayer = true
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.3
        pulse.toValue = 1.0
        pulse.duration = 0.34
        pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
        b.layer?.add(pulse, forKey: "statePulse")
    }

    @objc private func poll() { refresh() }

    @objc private func sampleThermalTick() {
        if anyAwake && (thermalSampleStale || pendingStop != nil) { enforceSafetyNets() }
        let sensor = thermalSensor
        let started = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let tempC = sensor.readSmoothedCelsius(count: 5, spacingMs: 20)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.appendThermalSample(tempC: tempC, date: started)
                if self.popover.isShown { self.renderThermalUI() }
                if self.anyAwake && self.pendingStop == nil { self.enforceSafetyNets() }
            }
        }
    }

    private func recordThermalSample() {
        let started = Date()
        appendThermalSample(tempC: thermalSensor.readSmoothedCelsius(count: 5, spacingMs: 20), date: started)
    }

    private func appendThermalSample(tempC: Double?, date: Date = Date()) {
        if let last = thermalHistory.last, date < last.date && last.date <= Date() { return }
        let state = ProcessInfo.processInfo.thermalState
        let ticks = cpuTicks()
        let usage = cpuUsage(from: previousCPUTicks, to: ticks)
        previousCPUTicks = ticks
        thermalHistory.append(ThermalSample(date: date, tempC: tempC, state: state, cpuPercent: usage))
        let cutoffDate = date.addingTimeInterval(-thermalHistoryWindow)
        if let firstValid = thermalHistory.firstIndex(where: { $0.date >= cutoffDate }), firstValid > 0 {
            thermalHistory.removeFirst(firstValid)
        }
    }

    // MARK: - Unified Slider Actions
    @objc private func timerSliderChanged(_ sender: NSSlider) {
        let idx = min(max(Int(sender.doubleValue.rounded()), 0), timerStopMinutes.count - 1)
        let newMinutes = timerStopMinutes[idx]
        if newMinutes != autoOffMinutes {
            autoOffMinutes = newMinutes
            if anyAwake, autoOffMinutes > 0 {
                startKeepAwakeTimer(minutes: autoOffMinutes)
            } else {
                cancelKeepAwakeTimer()
            }
        }
        updateTimerLabels()
    }

    @objc private func floorSliderChanged(_ sender: NSSlider) {
        let v = min(max(Int(sender.doubleValue.rounded()), floorMin), floorMax)
        if v != batteryFloorPercent {
            batteryFloorPercent = v
            UserDefaults.standard.set(v, forKey: floorKey)
        }
        renderText()
    }

    @objc private func thermalSliderChanged(_ sender: NSSlider) {
        let idx = min(max(Int(sender.doubleValue.rounded()), 0), thermalStopTemps.count - 1)
        let next = thermalStopTemps[idx]
        if next != thermalCutoffTempC {
            thermalCutoffTempC = next
            UserDefaults.standard.set(next, forKey: thermalKey)
            renderThermalUI()
            if anyAwake { enforceSafetyNets() }
        }
    }

    @objc private func thermalStateSliderChanged(_ sender: NSSlider) {
        let idx = min(max(Int(sender.doubleValue.rounded()), 0), thermalStateStops.count - 1)
        let next = thermalStateStops[idx]
        if next != thermalStateCutoff {
            thermalStateCutoff = next
            UserDefaults.standard.set(next, forKey: thermalStateKey)
            renderThermalUI()
            if anyAwake { enforceSafetyNets() }
        }
    }

    // MARK: - Auto-off Timer
    private func startKeepAwakeTimer(minutes: Int) {
        cancelKeepAwakeTimer()
        guard minutes > 0, anyAwake else { updateTimerLabels(); return }
        let seconds = TimeInterval(minutes * 60)
        timerEndDate = Date().addingTimeInterval(seconds)
        keepAwakeTimer = Timer.scheduledTimer(timeInterval: seconds, target: self,
                                              selector: #selector(keepAwakeTimerFired), userInfo: nil, repeats: false)
        if popover.isShown { startCountdownTicker() }
        updateTimerLabels()
    }

    private func cancelKeepAwakeTimer() {
        keepAwakeTimer?.invalidate(); keepAwakeTimer = nil
        countdownTicker?.invalidate(); countdownTicker = nil
        timerEndDate = nil
    }

    @objc private func keepAwakeTimerFired() {
        autoOffMinutes = 0
        timerSlider?.doubleValue = 0
        turnEverythingOff(reason: "Auto-off timer ended.")
    }

    private func startCountdownTicker() {
        countdownTicker?.invalidate()
        countdownTicker = Timer.scheduledTimer(timeInterval: 1, target: self,
                                               selector: #selector(countdownTick), userInfo: nil, repeats: true)
    }

    @objc private func countdownTick() { updateTimerLabels() }

    private func updateTimerLabels() {
        let idx = timerStopMinutes.firstIndex(of: autoOffMinutes) ?? 0
        let presetText = timerStopLabels[idx]
        if let end = timerEndDate, anyAwake {
            let remaining = Int(end.timeIntervalSinceNow.rounded())
            if remaining > 0 {
                let h = remaining / 3600, m = (remaining % 3600) / 60, s = remaining % 60
                let t = h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
                timerSlider?.displayValue(t, on: timerValueLabel)
                timerValueLabel?.textColor = brandAccentSoft
                countdownLabel?.stringValue = "\(t) left"
                return
            }
        }
        timerSlider?.displayValue(presetText, on: timerValueLabel)
        timerValueLabel?.textColor = .white
        countdownLabel?.stringValue = ""
    }

    // MARK: - Launch at Login
    @objc private func loginToggled(_ sender: NSSwitch) {
        do {
            if sender.state == .on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Sleepless: login item update failed: %@", error.localizedDescription)
            notify("Couldn't update Launch at login.")
        }
        sender.state = loginItemEnabled() ? .on : .off
        sender.play("transform.translation.y", [0, -2, 0.75, 0])
    }

    private func loginItemEnabled() -> Bool { SMAppService.mainApp.status == .enabled }

    // MARK: - Core State Sync
    @objc private func refresh() {
        if pendingStop != nil { turnEverythingOff(); return }
        let reading = readSleepDisabled()
        if reading == nil && (ownsLidDisable || lidClosedOn) {
            turnEverythingOff(reason: "Couldn't read lid mode.")
            return
        }
        let lidOn = reading == true
        if ownsLidDisable && !lidOn { stopLeaseWatchdog() }
        applyUI(lidOn: lidOn)
        if anyAwake { enforceSafetyNets() }
    }

    private func applyUI(lidOn: Bool) {
        lidClosedOn = lidOn
        if !anyAwake { cancelKeepAwakeTimer() }

        let (onBattery, discharging, percent) = batteryStatus() ?? (false, false, nil)
        let armed = lidOn && onBattery && discharging

        if let button = statusItem.button {
            let newImage: NSImage
            if lidOn {
                newImage = armed ? lidArmedGlyph : lidClosedGlyph
            } else if masterOn {
                newImage = awakeGlyph
            } else {
                newImage = offGlyph
            }
            if button.image !== newImage {
                button.image = newImage
                if !popover.isShown { pulseStatusItem() }
            }
            button.alphaValue = anyAwake ? 1.0 : 0.42
            let thermTag = thermalCutoffTempC > 0 ? "\(thermalCutoffTempC)°C" : "Off"
            let pctText = percent.map { "\($0)%" } ?? "?%"
            if lidOn {
                button.toolTip = armed
                    ? "Sleepless: lid-closed on battery (\(pctText)). Auto-off at \(batteryFloorPercent)% or \(thermTag)."
                    : "Sleepless: awake with lid closed. Thermal cutoff: \(thermTag)."
            } else if masterOn {
                button.toolTip = "Sleepless: preventing idle sleep. Thermal cutoff: \(thermTag)."
            } else if let lastStop = UserDefaults.standard.string(forKey: lastStopKey) {
                button.toolTip = "Sleepless: off. Last stop: \(lastStop)"
            } else {
                button.toolTip = "Sleepless: off. Mac sleeps normally."
            }
        }

        masterSwitch?.update(on: masterOn, enabled: pendingStop == nil)
        lidSwitch?.update(on: lidOn, enabled: pendingStop == nil)
        if pendingStop != nil { statusItem.button?.toolTip = "Sleepless: retrying stop. Keep the lid open." }

        let glyph = lidOn ? lidClosedGlyph : masterOn ? awakeGlyph : offGlyph
        if headerMark?.image !== glyph {
            headerMark?.image = glyph
            headerMark?.play("transform.rotation.z", [0, -0.2, 0.14, 0])
        }
        headerMark?.alphaValue = anyAwake ? 1 : 0.6
        let status = pendingStop != nil ? "Retrying stop" : anyAwake ? "Awake" : "Off"
        let color: NSColor = pendingStop != nil ? .systemOrange : anyAwake ? glassMint : glassText
        let text = NSMutableAttributedString(string: "• ", attributes: [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 15)])
        text.append(NSAttributedString(string: status))
        headerStatus?.attributedStringValue = text
        headerStatus?.sizeToFit()
        if let headerStatus { headerStatus.frame.origin.x = popoverWidth - 23 - headerStatus.frame.width }

        renderText()
        renderThermalUI()
        updateTimerLabels()
    }

    private func renderText() {
        floorSlider?.displayValue("\(batteryFloorPercent)%", on: floorValueLabel)
    }

    private func renderThermalUI() {
        let (riskLabel, riskColor) = thermalCutoffRisk(thermalCutoffTempC)
        let (stateStopLabel, stateStopColor) = thermalStateStopDisplay(thermalStateCutoff)
        let temp = thermalCutoffTempC > 0 ? "\(thermalCutoffTempC)°C" : "Off"
        let warning = thermalCutoffTempC == 0 || thermalCutoffTempC > 80 || thermalStateCutoff == 0
        if let badge = thermalLiveBadge {
            let soc = thermalCutoffTempC == 0 ? "SoC off" : temp
            let state = thermalStateCutoff == 0 ? "State off" : stateStopLabel
            badge.hoverTitle = thermalStateCutoff == 0 ? "macOS state limit off" : riskLabel
            badge.configure(text: "Limits  \(soc) · \(state)", color: thermalStateCutoff == 0 ? glassRed : riskColor,
                            showDot: !warning, trailingSymbol: warning ? "exclamationmark.triangle.fill" : "info.circle")
            badge.frame.origin.x = settings.frame.maxX - badge.frame.width
        }

        thermalSlider?.displayValue(temp, on: thermalValueLabel)
        thermalValueLabel?.textColor = riskColor

        thermalStateSlider?.displayValue(thermalStateCutoff > 0 ? "≥ \(stateStopLabel)" : "Off", on: thermalStateValueLabel)
        thermalStateValueLabel?.textColor = stateStopColor

        // Live vertical indicator lines directly on each slider track
        // Temperature always uses a single consistent color (brandAccentSoft).
        if let last = thermalHistory.last, last.isFresh, let soc = last.tempC {
            let numericStops = thermalStopTemps.filter { $0 > 0 }
            let idx = fractionalStopIndex(for: soc, numericStops: numericStops)
            thermalSlider?.markerFraction = idx / Double(thermalStopTemps.count - 1)
            thermalSlider?.markerColor = brandAccentSoft
        } else {
            thermalSlider?.markerFraction = nil
        }

        let liveState = ProcessInfo.processInfo.thermalState
        let (_, liveStateColor) = thermalDisplay(liveState)
        let stateFrac: Double
        switch liveState {
        case .nominal:  stateFrac = -0.06
        case .fair:     stateFrac = 0.0 / Double(thermalStateStops.count - 1)
        case .serious:  stateFrac = 1.0 / Double(thermalStateStops.count - 1)
        case .critical: stateFrac = 2.0 / Double(thermalStateStops.count - 1)
        @unknown default: stateFrac = -0.06
        }
        thermalStateSlider?.markerFraction = stateFrac
        thermalStateSlider?.markerColor = liveStateColor

        thermalGraph?.update(samples: thermalHistory, cutoff: thermalCutoffTempC, liveState: liveState)
    }

    // MARK: - Privileged pmset Control
    private enum ToggleResult: Equatable { case ok, grantMissing, failed(String) }

    @discardableResult
    private func setDisableSleep(_ on: Bool) -> ToggleResult {
        let (exit, err) = runPrivileged(["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"])
        if exit == 0 { return .ok }
        if err.range(of: "a password is required", options: .caseInsensitive) != nil
        || err.range(of: "not allowed", options: .caseInsensitive) != nil
        || err.range(of: "may not run", options: .caseInsensitive) != nil {
            return .grantMissing
        }
        return .failed(err.isEmpty ? "exit \(exit)" : err.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func runPrivileged(_ args: [String]) -> (exit: Int32, err: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"
        env["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
        process.environment = env
        let errPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() }
        catch {
            NSLog("Sleepless: failed to launch sudo: %@", error.localizedDescription)
            return (-1, "launch failed: \(error.localizedDescription)")
        }
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: errData, encoding: .utf8) ?? "")
    }

    // MARK: - Thermal + Battery + Low-Power-Mode Safety Nets
    private var thermalSampleStale: Bool {
        thermalCutoffTempC > 0 && thermalHistory.last?.isFresh != true
    }

    private func safetyBlockReason(checkLowPower: Bool = false) -> String? {
        if pendingStop != nil { return "Still retrying the previous stop." }
        let state = ProcessInfo.processInfo.thermalState

        // 1. CPU temperature guard (AC or battery). If the sensor can't be read, fall back
        //    to blocking at macOS thermalState Serious or worse.
        if thermalCutoffTempC > 0 {
            if thermalSampleStale { return "Temperature sample is out of date." }
            let socTempC = thermalHistory.last?.tempC
            if let socTempC, socTempC >= Double(thermalCutoffTempC) {
                return String(format: "SoC reached %.0f°C (limit %d°C).", socTempC, thermalCutoffTempC)
            }
            if socTempC == nil {
                switch state {
                case .nominal, .fair: break
                case .serious: return "Mac thermal state is Serious."
                case .critical: return "Mac thermal state is Critical."
                @unknown default: return "Thermal state could not be read."
                }
            }
        }
        // 2. macOS ProcessInfo.thermalState guard.
        if thermalStateCutoff > 0 && state.rawValue >= thermalStateCutoff {
            let (stateName, _) = thermalDisplay(state)
            let (limitName, _) = thermalStateStopDisplay(thermalStateCutoff)
            return "macOS thermal state is \(stateName) (limit \(limitName))."
        }
        guard let (onBattery, discharging, percent) = batteryStatus() else {
            return "Battery status could not be read."
        }
        if onBattery && discharging {
            guard let percent else {
                return "Battery level could not be read."
            }
            if percent <= batteryFloorPercent {
                return "Battery low (\(percent)%)."
            }
            if checkLowPower && ProcessInfo.processInfo.isLowPowerModeEnabled && !userForcedOn {
                return "Low Power Mode on."
            }
        }
        return nil
    }

    private func enforceSafetyNets() {
        if let reason = safetyBlockReason(checkLowPower: true) {
            turnEverythingOff(reason: reason)
        }
    }

    // MARK: - Readers (no root needed)
    private func readSleepDisabled() -> Bool? {
        let out = runCapture("/usr/bin/pmset", ["-g"])
        var hasSleepSetting = false
        for line in out.split(whereSeparator: { $0 == "\n" }) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.first?.lowercased() == "sleepdisabled" {
                guard fields.count == 2, ["0", "1"].contains(fields[1]) else { return nil }
                return fields[1] == "1"
            }
            if fields.first == "sleep", fields.count >= 2, Int(fields[1]) != nil { hasSleepSetting = true }
        }
        // Some macOS versions omit SleepDisabled when off. Reject empty or truncated reports.
        return hasSleepSetting && out.contains("System-wide power settings:") && out.contains("Currently in use:") ? false : nil
    }

    private func batteryStatus() -> (onBattery: Bool, discharging: Bool, percent: Int?)? {
        let out = runCapture("/usr/bin/pmset", ["-g", "batt"])
        guard let source = out.split(separator: "\n").first else { return nil }
        let onBattery = source.contains("Battery Power")
        guard onBattery != source.contains("AC Power") else { return nil }
        let discharging = out.range(of: "discharging", options: .caseInsensitive) != nil
        guard !onBattery || discharging else { return nil }
        var percent: Int? = nil
        for tok in out.split(whereSeparator: { " \t\n;".contains($0) }) {
            if tok.hasSuffix("%"), let v = Int(tok.dropLast()), (0...100).contains(v) { percent = v; break }
        }
        return (onBattery, discharging, percent)
    }

    private func notify(_ message: String) {
        let script = "display notification \"\(message)\" with title \"Sleepless\" sound name \"Tink\""
        _ = runCapture("/usr/bin/osascript", ["-e", script])
    }

    @discardableResult
    private func runCapture(_ launchPath: String, _ args: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"
        env["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { NSLog("Sleepless: failed to launch %@: %@", launchPath, error.localizedDescription); return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

@main
enum SleeplessApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        objc_setAssociatedObject(app, &delegateKey, delegate, .OBJC_ASSOCIATION_RETAIN)
        app.run()
    }
}

nonisolated(unsafe) private var delegateKey = 0
