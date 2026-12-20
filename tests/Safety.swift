// Compiled in the same file as AppDelegate only by tests/check-safety.
// Shadow the OS boundaries so no subprocess, real lease or preference write can escape.
private typealias LiveSensor = ThermalSensor

@main extension AppDelegate {
    private static var battery = "Now drawing from 'AC Power'"
    private static var batteryExit: Int32 = 0
    private static var lidReport: String?
    private static var lidExit: Int32 = 0
    private static var failWatchdog = false
    private static var ignoreRestore = false
    private static var disabled = false
    private static var denyRestore = false
    private static var restores = 0
    private static var notification = ""
    private static var released = 0
    private static var denyRelease = false
    private static var hardware = false

    private final class Process {
        var executableURL: URL?
        var arguments: [String]?
        var environment: [String: String]?
        var standardInput: Any?
        var standardOutput: Any?
        var standardError: Any?
        var terminationStatus: Int32 = 0
        var isRunning = false
        func waitUntilExit() {}
        @MainActor func run() throws {
            let args = arguments!
            var output = ""
            switch executableURL!.path {
            case "/usr/bin/pmset" where args == ["-g", "batt"]:
                output = battery
                terminationStatus = batteryExit
            case "/usr/bin/pmset" where args == ["-g"]:
                output = lidReport ?? (disabled ? " SleepDisabled\t1\n" : " SleepDisabled\t0\n")
                terminationStatus = lidExit
            case "/bin/sh" where args.contains("sleepless-watchdog"):
                if failWatchdog { throw CocoaError(.fileReadNoPermission) }
                isRunning = true
            case "/usr/bin/sudo" where args == ["-n", "/usr/bin/pmset", "-a", "disablesleep", "1"]:
                disabled = true
            case "/usr/bin/sudo" where args == ["-n", "/usr/bin/pmset", "-a", "disablesleep", "0"]:
                restores += 1
                if denyRestore { terminationStatus = 1 } else if !ignoreRestore { disabled = false }
            case "/usr/bin/osascript" where args.last?.hasPrefix("display notification ") == true:
                notification = args.last!
            default: fatalError("Unexpected command: \(args)")
            }
            if let pipe = standardOutput as? Pipe {
                pipe.fileHandleForWriting.write(Data(output.utf8))
                pipe.fileHandleForWriting.closeFile()
            }
            (standardError as? Pipe)?.fileHandleForWriting.closeFile()
        }
    }

    private final class FileManager: Foundation.FileManager, @unchecked Sendable {
        private static let instance = FileManager()
        override class var `default`: Foundation.FileManager { instance }
        override func urls(for directory: SearchPathDirectory, in domainMask: SearchPathDomainMask) -> [URL] {
            [Bundle.main.executableURL!.deletingLastPathComponent()]
        }
    }

    private final class UserDefaults {
        static let standard = UserDefaults()
        var values = [String: Any]()
        func set(_ value: Any, forKey key: String) { values[key] = value }
        func removeObject(forKey key: String) { values[key] = nil }
        func object(forKey key: String) -> Any? { values[key] }
        func string(forKey key: String) -> String? { values[key] as? String }
    }

    private final class ProcessInfo {
        static let processInfo = ProcessInfo()
        static let thermalStateDidChangeNotification = Foundation.ProcessInfo.thermalStateDidChangeNotification
        let processIdentifier = getpid()
        let environment = [String: String]()
        var thermalState = Foundation.ProcessInfo.ThermalState.nominal
        var isLowPowerModeEnabled = false
    }

    private final class ThermalSensor: @unchecked Sendable {
        var sample: Double?
        func readSmoothedCelsius(count: Int, spacingMs: UInt32) -> Double? { sample }
    }

    private func IOPMAssertionCreateWithName(_ type: CFString, _ level: IOPMAssertionLevel,
                                             _ name: CFString, _ id: inout IOPMAssertionID) -> IOReturn {
        if Self.hardware { return IOKit.IOPMAssertionCreateWithName(type, level, name, &id) }
        id = 42
        return kIOReturnSuccess
    }

    @discardableResult private func IOPMAssertionRelease(_ id: IOPMAssertionID) -> IOReturn {
        Self.released += 1
        if Self.hardware { return IOKit.IOPMAssertionRelease(id) }
        precondition(id == 42)
        return Self.denyRelease ? kIOReturnError : kIOReturnSuccess
    }

    private func tick(_ temp: Double) {
        thermalSensor.sample = temp
        let previous = thermalHistory.last?.date
        sampleThermalTick()
        let deadline = Date().addingTimeInterval(3)
        while thermalHistory.last?.date == previous && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(thermalHistory.last?.date != previous && thermalHistory.last?.tempC == temp)
    }

    static func main() {
        _ = NSApplication.shared
        let app = AppDelegate()
        app.statusItem = NSStatusItem()
        if CommandLine.arguments.last == "--hardware" {
            hardware = true
            guard let temp = LiveSensor().readSmoothedCelsius(), Foundation.ProcessInfo.processInfo.thermalState == .nominal,
                  temp < 60 else { print("SKIP: need a live reading below 60°C and Nominal state."); exit(2) }
            app.appendThermalSample(tempC: temp)
            app.thermalCutoffTempC = Int(temp)
            app.setIdleAssertion(true)
            let id = app.sleepAssertionID
            guard app.hasSleepAssertion, IOPMAssertionCopyProperties(id)?.takeRetainedValue() != nil else {
                print("FAIL: could not confirm the temporary assertion in IOKit.")
                exit(1)
            }
            app.tick(temp)
            guard notification.contains("SoC reached"), released == 1, !app.anyAwake,
                  IOPMAssertionCopyProperties(id)?.takeRetainedValue() == nil else {
                print("FAIL: could not confirm a thermal stop and release in IOKit.")
                exit(1)
            }
            print("PASS: live \(temp)°C tripped test-only \(Int(temp))°C. IOKit confirmed release. Lid mode untested.")
            return
        }

        let info = ProcessInfo.processInfo
        let baseline: [integer_t] = [100, 400, 200, 30]
        precondition(cpuUsage(from: nil, to: baseline) == nil)
        precondition(cpuUsage(from: baseline, to: nil) == nil)
        precondition(cpuUsage(from: baseline, to: baseline) == nil)
        precondition(cpuUsage(from: baseline, to: [100, 400, 300, 30]) == 0)
        precondition(cpuUsage(from: baseline, to: [110, 415, 270, 35]) == 30)
        precondition(cpuUsage(from: baseline, to: [110, 420, 200, 30]) == 100)
        precondition(cpuUsage(from: [-1, 0, 0, 0], to: [1, 0, 6, 0]) == 25)
        print("PASS: combined CPU usage, idle, saturation, counter wrap and unavailable samples")

        for limit in thermalStopTemps {
            app.thermalCutoffTempC = limit
            for stateLimit in thermalStateStops {
                app.thermalStateCutoff = stateLimit
                for state in [Foundation.ProcessInfo.ThermalState.nominal, .fair, .serious, .critical] {
                    info.thermalState = state
                    let stateTrip = stateLimit > 0 && state.rawValue >= stateLimit
                    for temp: Double? in [nil, Double(limit) - 0.01, Double(limit), 99] {
                        app.appendThermalSample(tempC: temp)
                        let heatTrip = limit > 0 && (temp.map { $0 >= Double(limit) } ?? (state.rawValue >= 2))
                        precondition((app.safetyBlockReason() != nil) == (stateTrip || heatTrip),
                                     "limit \(limit), state limit \(stateLimit), \(state), \(String(describing: temp))")
                    }
                }
            }
        }
        print("PASS: thermal limits, exact boundaries, missing sensor, both Off settings")
        app.thermalCutoffTempC = 85
        app.thermalStateCutoff = 2
        info.thermalState = .nominal
        app.appendThermalSample(tempC: 85)
        app.setIdleAssertion(false)
        precondition(app.performLidToggle(wantOn: true) && !app.anyAwake)
        for lid in [false, true] {
            for onBattery in [false, true] {
                battery = onBattery ? "Battery Power\n100%; discharging;" : "AC Power"
                for byState in [false, true] {
                    disabled = lid
                    app.ownsLidDisable = lid
                    app.lidClosedOn = lid
                    app.userForcedOn = true
                    app.setIdleAssertion(true)
                    app.startKeepAwakeTimer(minutes: 15)
                    restores = 0
                    released = 0
                    notification = ""
                    info.thermalState = byState ? .serious : .nominal
                    app.tick(byState ? 45 : 85)
                    precondition(!app.anyAwake && !disabled && !app.ownsLidDisable && !app.hasSleepAssertion)
                    precondition(released == 1 && restores == (lid ? 1 : 0) && app.keepAwakeTimer == nil)
                    precondition(notification.contains(byState ? "Serious" : "SoC reached"))
                }
            }
        }
        print("PASS: refused hot start and released both simulated controls on AC and battery")
        info.thermalState = .nominal
        app.appendThermalSample(tempC: 45)
        battery = "Battery Power\n15%; discharging;"
        precondition(app.safetyBlockReason()?.contains("Battery low") == true)
        battery = "Battery Power\ndischarging;"
        precondition(app.safetyBlockReason()?.contains("could not be read") == true)
        battery = "Battery Power\n50%; discharging;"
        info.isLowPowerModeEnabled = true
        app.setIdleAssertion(true)
        app.enforceSafetyNets()
        precondition(!app.anyAwake && notification.contains("Low Power Mode"))
        app.userForcedOn = true
        app.setIdleAssertion(true)
        app.enforceSafetyNets()
        precondition(app.hasSleepAssertion)
        app.tick(85)
        precondition(!app.anyAwake && notification.contains("SoC reached"))
        info.isLowPowerModeEnabled = false
        app.appendThermalSample(tempC: 45)
        print("PASS: battery floor, missing percentage, Low Power Mode override still respects heat")

        var failures = 0
        func check(_ ok: Bool, _ message: String) {
            print(ok ? "PASS: \(message)" : "FAIL: \(message)")
            if !ok { failures += 1 }
        }
        battery = ""
        check(app.safetyBlockReason() != nil, "block when battery query fails completely")
        for invalid in ["unknown", "Battery Power", "Battery Power\n101%; discharging;"] {
            battery = invalid
            precondition(app.safetyBlockReason() != nil)
        }
        battery = "AC Power"
        batteryExit = 1
        app.setIdleAssertion(true)
        app.tick(45)
        check(!app.anyAwake && notification.contains("Battery status"), "fail closed on pmset error even with output")
        batteryExit = 0
        app.thermalHistory = [ThermalSample(date: Date().addingTimeInterval(-300), tempC: 45, state: .nominal, cpuPercent: nil)]
        app.thermalSensor.sample = 90
        check(app.safetyBlockReason() != nil, "reject a five-minute-old cool sample when the sensor is hot")
        app.setIdleAssertion(true)
        app.tick(45)
        check(!app.anyAwake && notification.contains("out of date"), "stop before waiting on a stalled reader")
        app.appendThermalSample(tempC: 95)
        app.appendThermalSample(tempC: 45, date: Date().addingTimeInterval(-1))
        check(app.safetyBlockReason()?.contains("SoC") == true, "ignore a delayed cool sample")
        let idle = AppDelegate()
        idle.statusItem = NSStatusItem()
        idle.appendThermalSample(tempC: 45)
        denyRelease = true
        idle.setIdleAssertion(true)
        notification = ""
        idle.tick(86)
        check(idle.hasSleepAssertion && !notification.contains("turned off"),
              "track a failed idle assertion release and avoid false success")
        denyRelease = false
        idle.tick(45)
        check(!idle.anyAwake && idle.pendingStop == nil && notification.contains("SoC reached"),
              "retry the same idle assertion after cooling and report the original cause")
        app.appendThermalSample(tempC: 45)
        let scratch = Bundle.main.executableURL!.deletingLastPathComponent()
        precondition(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask) == [scratch])
        failWatchdog = true
        check(app.performLidToggle(wantOn: true) && !disabled && app.leaseTimer == nil,
              "refuse lid mode when the watchdog cannot start")
        failWatchdog = false
        precondition(!app.performLidToggle(wantOn: true) && disabled && app.ownsLidDisable)
        let firstLease = app.leaseFileURL!
        denyRestore = true
        notification = ""
        app.tick(86)
        check(disabled && app.ownsLidDisable && app.leaseTimer != nil && app.pendingStop != nil &&
              FileManager.default.fileExists(atPath: firstLease.path) && !notification.contains("turned off"),
              "retain responsibility and avoid false success after failed lid restore")
        app.thermalSensor.sample = 45
        app.appendThermalSample(tempC: 45)
        app.refresh()
        check(!app.hasSleepAssertion, "stay off after cooling despite failed lid restore")
        denyRestore = false
        ignoreRestore = true
        app.refresh()
        check(app.pendingStop != nil && app.ownsLidDisable, "reject a successful command if the flag remains on")
        ignoreRestore = false
        for invalid in ["", "SleepDisabled ?", "System-wide power settings:\nCurrently in use:"] {
            lidReport = invalid
            app.refresh()
            precondition(app.ownsLidDisable && app.pendingStop != nil && !app.hasSleepAssertion)
        }
        lidReport = "SleepDisabled 0"
        lidExit = 1
        app.refresh()
        check(app.ownsLidDisable && !notification.contains("turned off"), "require successful readback")
        lidExit = 0
        lidReport = "System-wide power settings:\nCurrently in use:\n sleep 1 (sleep prevented by powerd)"
        app.tick(45)
        check(!app.anyAwake && !app.ownsLidDisable && app.pendingStop == nil && app.leaseTimer == nil &&
              !FileManager.default.fileExists(atPath: firstLease.path) && notification.contains("turned off"),
              "confirm recovery before removing the lease and reporting success")
        lidReport = nil
        disabled = true
        app.refresh()
        check(!app.hasSleepAssertion, "observing a global lid flag cannot request a new idle assertion")
        disabled = false
        app.refresh()
        precondition(!app.performLidToggle(wantOn: true) && app.leaseFileURL != firstLease)
        app.refreshLeaseTick()
        check(disabled && app.ownsLidDisable, "retain a healthy lid session on renewal")
        app.watchdog?.isRunning = false
        app.refreshLeaseTick()
        check(!disabled && !app.anyAwake, "restore sleep when the watchdog disappears")
        precondition(!app.performLidToggle(wantOn: true))
        denyRestore = true
        app.keepAwakeTimerFired()
        check(app.pendingStop != nil && !notification.contains("turned off"), "timer waits for restoration too")
        app.releaseOwnedSleepOnExit()
        check(app.ownsLidDisable && FileManager.default.fileExists(atPath: app.leaseFileURL!.path),
              "leave the watchdog armed on failed quit cleanup")
        denyRestore = false
        app.releaseOwnedSleepOnExit()
        check(!app.ownsLidDisable && !disabled && app.leaseFileURL == nil, "disarm on confirmed quit cleanup")

        let ui = AppDelegate()
        ui.statusItem = NSStatusItem()
        ui.setIdleAssertion(false)
        var gray = false
        for height: CGFloat in [800, 700, 600, 450] {
            let controller = ui.makeContentController(maxHeight: height)
            ui.popover.contentViewController = controller
            ui.popover.contentSize = controller.view.frame.size
            ui.applyUI(lidOn: false)
            let collapsed = ui.popover.contentSize
            precondition(collapsed.height <= height && ui.settings.isHidden)
            precondition(!ui.thermalGraph.isHiddenOrHasHiddenAncestor && ui.timerSlider.isHiddenOrHasHiddenAncestor)
            let root = (controller.view as? NSScrollView)?.documentView ?? controller.view
            ui.settingsButton.performClick(nil)
            precondition(!ui.settings.isHidden && ui.popover.contentSize.height > collapsed.height)
            precondition(ui.popover.contentSize.height <= height && ui.settings.frame.maxY <= root.frame.height)
            precondition((controller.view is NSScrollView) == (root.frame.height > height))
            let style = ui.settings.subviews.compactMap { $0 as? NSSegmentedControl }.first!
            precondition(root.usesGrayGlass == gray && style.selectedSegment == (gray ? 1 : 0))
            gray.toggle()
            style.selectedSegment = gray ? 1 : 0
            precondition(style.sendAction(style.action, to: style.target))
            precondition(root.usesGrayGlass == gray && !ui.anyAwake)
            for slider: NSSlider in [ui.timerSlider, ui.floorSlider, ui.thermalSlider, ui.thermalStateSlider] {
                for value in Int(slider.minValue)...Int(slider.maxValue) {
                    slider.doubleValue = Double(value)
                    precondition(slider.sendAction(slider.action, to: slider.target))
                    if slider === ui.timerSlider { precondition(ui.autoOffMinutes == timerStopMinutes[value]) }
                    if slider === ui.floorSlider { precondition(ui.batteryFloorPercent == value) }
                    if slider === ui.thermalSlider { precondition(ui.thermalCutoffTempC == thermalStopTemps[value]) }
                    if slider === ui.thermalStateSlider { precondition(ui.thermalStateCutoff == thermalStateStops[value]) }
                }
            }
            ui.setIdleAssertion(true)
            ui.startKeepAwakeTimer(minutes: 15)
            let deadline = ui.timerEndDate
            ui.settingsButton.performClick(nil)
            precondition(ui.settings.isHidden && ui.popover.contentSize == collapsed && root.frame.size == collapsed)
            precondition(!ui.countdownLabel.stringValue.isEmpty && ui.timerEndDate == deadline)
            ui.turnEverythingOff()
            precondition(ui.countdownLabel.stringValue.isEmpty)
        }
        print("PASS: settings expand and collapse without hiding the graphs or restarting the timer")
        print("PASS: glass appearance changes in place and survives rebuilding the popover")
        print("PASS: slider settings in full, compact and scrolling popovers")
        let readings = ui.thermalGraph.subviews.compactMap { $0 as? NSTextField }
        let sample = ThermalSample(date: Date(), tempC: nil, state: .fair, cpuPercent: 38)
        ui.thermalGraph.update(samples: [sample], cutoff: 85, liveState: .fair)
        precondition(readings.contains { $0.stringValue.contains("38%") })
        precondition(readings.contains { $0.stringValue.contains("—") && $0.stringValue.contains("Fair") })
        let stale = ThermalSample(date: Date().addingTimeInterval(-60), tempC: 61, state: .fair, cpuPercent: 38)
        ui.thermalGraph.update(samples: [stale], cutoff: 85, liveState: .nominal)
        precondition(readings.allSatisfy { $0.stringValue.hasPrefix("—") })
        print("PASS: CPU remains visible without a temperature and stale readings are hidden")

        ui.settingsButton.performClick(nil)
        ui.appendThermalSample(tempC: 85)
        ui.setIdleAssertion(true)
        ui.thermalSlider.doubleValue = Double(thermalStopTemps.firstIndex(of: 85)!)
        notification = ""
        precondition(ui.thermalSlider.sendAction(ui.thermalSlider.action, to: ui.thermalSlider.target))
        check(!ui.anyAwake && !ui.hasSleepAssertion && notification.contains("SoC reached"),
              "lowering the slider to the current temperature stops a simulated session")
        exit(failures == 0 ? 0 : 1)
    }
}
