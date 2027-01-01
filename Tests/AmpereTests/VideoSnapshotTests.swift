import XCTest
import AppKit
@testable import Ampere

/// Renders the real panel in the states the product video shows
/// (Video/make-video.sh). Nothing here touches hardware: PanelSnapshot
/// builds the monitors and draws the panel, and says how. Skipped unless
/// AMPERE_VIDEO_DIR names the output directory, so a normal `swift test`
/// run is unaffected.
@MainActor
final class VideoSnapshotTests: XCTestCase {
    private static let registrationKeys = [
        "registration.active", "registration.email", "registration.name",
        "registration.licenseKey", "registration.free", "registration.serverURL",
    ]

    func testExportPanels() throws {
        guard let dir = ProcessInfo.processInfo.environment["AMPERE_VIDEO_DIR"] else {
            throw XCTSkip("AMPERE_VIDEO_DIR not set; only Video/make-video.sh runs this exporter")
        }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try PanelSnapshot.stampReleaseVersion()

        // RegistrationManager reads UserDefaults.standard, which in a test
        // process is the xctest tool's domain: seed it for the registered
        // renders and clean up afterwards. The server override guarantees
        // the manager's deferred verify (15 s after init) can never reach
        // the real license server with the placeholder registration, even
        // if the process outlives that timer.
        let defaults = UserDefaults.standard
        defer { for key in Self.registrationKeys { defaults.removeObject(forKey: key) } }
        for key in Self.registrationKeys { defaults.removeObject(forKey: key) }
        defaults.set("http://127.0.0.1:9", forKey: "registration.serverURL")
        defaults.set(true, forKey: "registration.active")
        defaults.set("alex@example.com", forKey: "registration.email")
        defaults.set("Alex Appleseed", forKey: "registration.name")
        let registered = RegistrationManager()
        // A free license: registered, locked bounds, Keep Awake withheld.
        defaults.set(true, forKey: "registration.free")
        let free = RegistrationManager()
        defaults.set(false, forKey: "registration.free")
        XCTAssertTrue(registered.isRegistered)
        XCTAssertEqual(registered.tier, .paid)
        XCTAssertEqual(free.tier, .free)

        let charging = Self.battery(percentage: 47, amperage: 3390, adapterWatts: 65.1, electronicsWatts: 23.3)
        let holding = Self.battery(percentage: 60, amperage: 0, adapterWatts: 23.1, electronicsWatts: 23.1)
        let draining = Self.battery(percentage: 74, amperage: -1850, adapterWatts: 0, electronicsWatts: 22.6)
        let toFull = Self.battery(percentage: 81, amperage: 2140, adapterWatts: 52.4, electronicsWatts: 26.1)

        var panels: [(String, BatteryMonitor, RegistrationManager)] = []

        let chargingMonitor = PanelSnapshot.monitor()
        chargingMonitor.state = charging
        chargingMonitor.chargeToUpperBound = true
        panels.append(("charging", chargingMonitor, registered))

        let holdingMonitor = PanelSnapshot.monitor()
        holdingMonitor.state = holding
        holdingMonitor.chargingPaused = true
        panels.append(("holding", holdingMonitor, registered))

        let dischargeMonitor = PanelSnapshot.monitor(prefs: ["autoDischargeEnabled": true])
        dischargeMonitor.state = draining
        dischargeMonitor.chargingPaused = true
        dischargeMonitor.activeDischarging = true
        panels.append(("discharge", dischargeMonitor, registered))

        let fullMonitor = PanelSnapshot.monitor(prefs: ["chargeToFull": true])
        fullMonitor.state = toFull
        panels.append(("full", fullMonitor, registered))

        // The video shows this panel under a menu bar whose clock reads
        // 9:41 AM (MenuBarMock in Video/IntroVideo.swift), and that menu bar
        // reads this panel's charge and status. A two hour session that
        // began at that moment ends at 11:41 AM.
        let awakeMonitor = PanelSnapshot.monitor(prefs: [
            "keepAwakeEnabled": true,
            "keepAwakeMinutes": 120,
            "keepAwakeDeadline": PanelSnapshot.nextClockTime(hour: 11, minute: 41).timeIntervalSince1970,
        ])
        awakeMonitor.state = holding
        awakeMonitor.chargingPaused = true
        panels.append(("keepawake", awakeMonitor, registered))

        let manualMonitor = PanelSnapshot.monitor(prefs: ["autoManageEnabled": false])
        manualMonitor.state = charging
        panels.append(("manual", manualMonitor, registered))

        // A free license holds the default range with the bounds locked. A
        // copy with no license never shows the panel: it is held at the
        // registration window.
        let freeMonitor = PanelSnapshot.monitor(license: .free)
        freeMonitor.state = holding
        freeMonitor.chargingPaused = true
        panels.append(("free", freeMonitor, free))

        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        for (name, monitor, registration) in panels {
            let picture = try PanelSnapshot.capture(name, monitor: monitor, registration: registration, scale: 3)
            guard let png = picture.representation(using: .png, properties: [:]) else {
                throw PanelSnapshot.ExportError("PNG encoding failed for \(name)")
            }
            try png.write(to: out.appendingPathComponent("\(name).png"))
        }
    }

    // MARK: - Fixtures

    private static func battery(percentage: Int, amperage: Double, adapterWatts: Double,
                                electronicsWatts: Double) -> BatteryState {
        let voltage = 12.33
        let maxCapacity = 5874
        let adapterVoltage = 20.02
        return BatteryState(
            percentage: percentage, cycleCount: 112, isCharging: amperage > 0,
            adapterConnected: true, health: "94%", temperature: 30.4, timeRemaining: "",
            designCapacity: 6249, maxCapacity: maxCapacity,
            currentCapacity: percentage * maxCapacity / 100,
            amperage: amperage, voltage: voltage, adapterWatts: adapterWatts,
            adapterAmperage: adapterWatts / adapterVoltage * 1000, adapterVoltage: adapterVoltage,
            electronicsWatts: electronicsWatts, batteryWatts: voltage * amperage / 1000,
            batteryAgeYears: "1y 8m", batteryAgeDays: "608d", fullyCharged: false)
    }
}
