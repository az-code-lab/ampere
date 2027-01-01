import XCTest
import SwiftUI
import AppKit
@testable import Ampere

/// What the two picture exporters share: VideoSnapshotTests (the panels the
/// product video shows) and ScreenshotTests (the picture in the README and
/// on the website). Nothing here touches hardware: the monitor is built
/// with a fake IO and never started, and every state is set directly.
///
/// The panel goes through a real NSHostingView in a window rather than
/// ImageRenderer: the switch toggles and the range slider are AppKit-backed
/// on macOS, and ImageRenderer draws those as placeholders. The window sits
/// below the desktop picture, so nothing appears on screen.
@MainActor
enum PanelSnapshot {
    struct ExportError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private final class CapturePanel: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    /// The panel header shows AppVersion.current, which a dev build takes
    /// from `git describe` ("v0.0.65-1-g2198675"); a release build reads
    /// the bare tag from its bundle. A picture should show what users
    /// install, so this points git (through GIT_DIR, for the one describe
    /// call the lazily computed version makes) at a throwaway repository
    /// whose only tag is the latest release tag of this checkout. Call it
    /// before anything reads the version: it is computed once.
    static func stampReleaseVersion() throws {
        let latest = try git(["describe", "--tags", "--abbrev=0"], in: FileManager.default.currentDirectoryPath)
        let version = latest.hasPrefix("v") ? String(latest.dropFirst()) : latest
        let stamp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ampere-picture-version-\(getpid())", isDirectory: true)
        try FileManager.default.createDirectory(at: stamp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stamp) }
        let identity = ["-c", "user.name=Ampere", "-c", "user.email=pictures@ampere.invalid",
                        "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false"]
        _ = try git(["init", "-q"], in: stamp.path)
        _ = try git(identity + ["commit", "-q", "--allow-empty", "-m", version], in: stamp.path)
        _ = try git(identity + ["tag", version], in: stamp.path)
        setenv("GIT_DIR", stamp.appendingPathComponent(".git").path, 1)
        defer { unsetenv("GIT_DIR") }
        XCTAssertEqual(AppVersion.current, version)
    }

    private static func git(_ arguments: [String], in directory: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ExportError("git \(arguments.joined(separator: " ")) failed in \(directory)")
        }
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// The next moment the clock reads `hour`:`minute`, for the end of a
    /// pictured Keep Awake session. The panel's "until 3:45 PM" label shows
    /// the clock time alone, so it reads the same whatever the clock says at
    /// export time.
    static func nextClockTime(hour: Int, minute: Int) -> Date {
        Calendar.current.nextDate(after: Date(), matching: DateComponents(hour: hour, minute: minute, second: 0),
                                  matchingPolicy: .nextTime)!
    }

    /// A monitor that is never started: no helper install, no SMC read or
    /// write, no cleanup-job registration. Any privileged call fails the
    /// test instead of touching the system. The bounds are 40 to 60 unless
    /// `prefs` says otherwise.
    static func monitor(prefs: [String: Any] = [:], license: LicenseTier = .paid) -> BatteryMonitor {
        let preferences = MemoryBatteryPreferences()
        preferences.values["chargeLowerBound"] = 40
        preferences.values["chargeUpperBound"] = 60
        for (key, value) in prefs { preferences.values[key] = value }
        var io = BatteryMonitor.IO()
        io.battery = { XCTFail("battery read during snapshot"); return nil }
        io.lidClosed = { false }
        io.sleepDisabled = { false }
        io.readKey = { _ in nil }
        io.chargeTerminateKey = { .present }
        io.registeredNativeLimits = { [] }
        io.writeHelper = { _ in XCTFail("helper write during snapshot"); return false }
        io.helperInstalled = { true }
        io.helperAuthorized = { true }
        io.helperStale = { false }
        io.installHelper = { XCTFail("helper install during snapshot"); return false }
        io.setupRefusal = { nil }
        io.competingInstance = { nil }
        io.runAsAdmin = { _ in XCTFail("administrator command during snapshot"); return .failed }
        io.cleanupDaemonBundlePath = { nil }
        io.cleanupDaemonRegistered = { _ in true }
        return BatteryMonitor(license: license, defaults: preferences,
                              io: io, startMonitoring: false)
    }

    /// The panel in the light appearance, drawn at `scale` pixels per
    /// point. `settings` is where the panel reads its own display choices
    /// from (°C or °F and the like); `name` is for the error messages.
    static func capture(_ name: String, monitor: BatteryMonitor, registration: RegistrationManager,
                        scale: CGFloat, settings: UserDefaults = .standard) throws -> NSBitmapImageRep {
        let light = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: ContentView(monitor: monitor, registration: registration)
            .defaultAppStorage(settings))
        host.appearance = light
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        // A key window, or the switches draw in the gray inactive style;
        // a non-activating panel takes key status without activating this
        // process, so the user's frontmost app stays where it is.
        let window = CapturePanel(contentRect: host.frame, styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = light
        window.backgroundColor = .windowBackgroundColor
        window.contentView = host
        // On screen as far as AppKit is concerned (so layout and display
        // run), yet under the desktop picture so nobody sees it.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.setFrameOrigin(.zero)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        guard size.width > 0, size.height > 0 else { throw ExportError("empty layout for \(name)") }
        window.setContentSize(size)
        host.frame = NSRect(origin: .zero, size: size)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { throw ExportError("bitmap allocation failed for \(name)") }
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }
}
