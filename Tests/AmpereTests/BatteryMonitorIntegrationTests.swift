import XCTest
import SwiftUI
@testable import Ampere
import Shared

final class MemoryBatteryPreferences: BatteryPreferences {
    var values: [String: Any] = ["autoManageEnabled": true]
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
    func removeObject(forKey key: String) { values.removeValue(forKey: key) }
}

/// Drives the actual monitor, including its background queue and main-queue
/// completions. Every privileged operation and hardware read is replaced.
final class BatteryMonitorIntegrationTests: XCTestCase {
    private final class Hardware {
        final class Gate {
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
        }
        var percentage = 50
        var connected = true
        /// True: the battery cannot be read this tick (IOKit failure).
        var unreadable = false
        var full = false
        var authorized = true
        var stale = false
        var installed = true
        var installs = 0
        /// False: the administrator prompt is cancelled.
        var installSucceeds = true
        /// True: a successful install also does what the real setup script
        /// does around it, the helper's restore and then a fresh watchdog.
        /// Off by default so the tests that are not about the install keep
        /// their write lists to what the monitor itself asked for.
        var installRunsItsScript = false
        /// What the administrator prompt behind Revoke leaves of the helper:
        /// answered, this account's access goes, and the helper itself goes
        /// too when no other account uses it; cancelled, nothing changes.
        /// Nil: no such prompt is expected.
        enum Revoke { case otherAccountsRemain, lastAccount, cancelled }
        var revoke: Revoke?
        /// Non-nil: an earlier Ampere process holds charge control.
        var competing: String?
        /// Non-nil: an installed copy the cleanup job should watch.
        var bundlePath: String?
        var daemonRegistered = false
        /// True: the SMC has no CHTE key (macOS 27 firmware), so the
        /// monitor takes the macOS charge-limit path.
        var chteMissing = false
        /// How many CHTE probes the SMC leaves unanswered (a transient
        /// IOKit failure) before it answers.
        var chteUnansweredProbes = 0
        /// True: this macOS has no charge limit (the PowerUI client class
        /// behind it is missing), as on macOS 15.
        var nativeClientMissing = false
        /// False: `pmset -g battlimit` fails, as it does where the getter
        /// does not exist.
        var limitsReadable = true
        /// The targets "powerd" enforces, as the native commands leave them.
        var registered: [Int] = []
        /// False: the helper's native-limit writes succeed but powerd never
        /// applies them (`registered` stays as it is).
        var enforcesLimits = true
        /// True: powerd's charge-to-full override is set (macOS is charging
        /// to full to calibrate the battery and ignores every limit).
        var chargeToFullOverride = false
        var clock = Date()
        /// What the owner answers at the authentication prompt behind the
        /// display option; nil leaves the prompt up until answerPrompt.
        var ownerAnswer: OwnerAuthentication.Outcome? = .granted
        /// The reason given to each prompt, in order.
        var prompts: [String] = []
        private var pendingPrompt: ((OwnerAuthentication.Outcome) -> Void)?
        /// What the monitor asked to be run at each power-source change,
        /// while it is subscribed. The real Mac's own changes never reach
        /// a monitor under test: they arrive whenever its battery ticks,
        /// and each one is a poll the test did not ask for.
        private var powerSourceHandler: (() -> Void)?
        /// True while the monitor is subscribed to power-source changes.
        var observingPowerSource: Bool { powerSourceHandler != nil }
        let preferences = MemoryBatteryPreferences()
        private let lock = NSLock()
        private var commands: [String] = []
        private var gate: (String, Gate)?
        private var installGate: Gate?
        private var revokeGate: Gate?
        private var chte: UInt8 = 1
        private var chie: UInt8 = 0
        private var held = false
        private var watchdog = false
        private var failingCommands: Set<String> = []
        /// True: the discharge command writes CHIE and disables sleep, then
        /// fails (its watchdog spawn and the CHIE rollback both failed), so
        /// the override stays in force with the command reported failed.
        var dischargeFailsAfterApplying = false
        /// True while CHIE reads as discharging.
        var dischargeApplied: Bool { lock.lock(); defer { lock.unlock() }; return chie == 8 }
        /// True while the helper's sleep override (discharge or hold) is in force.
        var sleepOverridden: Bool { lock.lock(); defer { lock.unlock() }; return held }
        /// True while CHTE reads as inhibit.
        var chargingInhibited: Bool { lock.lock(); defer { lock.unlock() }; return chte == 1 }
        /// True while a crash watchdog the helper spawned has not been retired.
        var watchdogRunning: Bool { lock.lock(); defer { lock.unlock() }; return watchdog }

        var writes: [String] {
            lock.lock(); defer { lock.unlock() }
            return commands
        }

        func blockNext(_ command: String) -> Gate {
            let next = Gate()
            lock.lock(); defer { lock.unlock() }
            gate = (command, next)
            return next
        }

        /// The next administrator prompt for the helper install stays up
        /// until the gate is released.
        func blockInstall() -> Gate {
            let next = Gate()
            lock.lock(); defer { lock.unlock() }
            installGate = next
            return next
        }

        /// The next administrator prompt behind Revoke stays up until the
        /// gate is released.
        func blockRevoke() -> Gate {
            let next = Gate()
            lock.lock(); defer { lock.unlock() }
            revokeGate = next
            return next
        }

        func fail(_ command: String) {
            lock.lock(); defer { lock.unlock() }
            failingCommands.insert(command)
        }

        func stopFailing(_ command: String) {
            lock.lock(); defer { lock.unlock() }
            failingCommands.remove(command)
        }

        func resetChargingKey() {
            lock.lock(); defer { lock.unlock() }
            chte = 0
        }

        /// The owner answers the prompt that `ownerAnswer = nil` left up.
        func answerPrompt(_ outcome: OwnerAuthentication.Outcome,
                          file: StaticString = #filePath, line: UInt = #line) {
            guard let reply = pendingPrompt else { return XCTFail("No prompt is up", file: file, line: line) }
            pendingPrompt = nil
            reply(outcome)
        }

        /// The power source changed (plug, unplug, a charge tick): the
        /// notification the monitor polls on.
        func powerSourceChanged(file: StaticString = #filePath, line: UInt = #line) {
            guard let handler = powerSourceHandler else {
                return XCTFail("The monitor is not observing the power source", file: file, line: line)
            }
            handler()
        }

        /// Someone else (System Settings, another tool) cleared the limit.
        func clearRegisteredLimits() {
            lock.lock(); defer { lock.unlock() }
            registered = []
        }

        func write(_ command: String) -> Bool {
            lock.lock()
            let waiting = gate?.0 == command ? gate?.1 : nil
            if waiting != nil { gate = nil }
            lock.unlock()
            if let waiting {
                waiting.entered.signal()
                guard waiting.release.wait(timeout: .now() + 3) == .success else { return false }
            }
            lock.lock(); defer { lock.unlock() }
            commands.append(command)
            // sudo runs the helper for an account that holds its rule only.
            guard installed, authorized else { return false }
            guard !failingCommands.contains(command) else { return false }
            switch command {
            case "inhibit": chte = 1
            case "allow": chte = 0
            case "nodischarge": chie = 0; held = false; watchdog = false
            case "restore": chte = 0; chie = 0; held = false; registered = []; watchdog = false
            case "native-limit-release": registered = []
            case "hold-sleep": held = true
            case "release-sleep-hold": held = false
            default:
                if command.hasPrefix("discharge:") { chie = 8; held = true; watchdog = !dischargeFailsAfterApplying }
                if command.hasPrefix("spawn-watchdog:") { watchdog = true }
                if command.hasPrefix("register-daemon:") { daemonRegistered = true }
                if command.hasPrefix("native-limit:"), enforcesLimits,
                   let n = Int(command.dropFirst("native-limit:".count)) {
                    registered = [n]
                }
            }
            return !(dischargeFailsAfterApplying && command.hasPrefix("discharge:"))
        }

        func reading() -> BatteryState {
            BatteryState(percentage: percentage, cycleCount: 1, isCharging: false,
                adapterConnected: connected, health: "100%", temperature: 20,
                timeRemaining: "", designCapacity: 5000, maxCapacity: 5000,
                currentCapacity: 2500, amperage: 0, voltage: 12, adapterWatts: 20,
                adapterAmperage: 1000, adapterVoltage: 20, electronicsWatts: 20,
                batteryWatts: 0, batteryAgeYears: "", batteryAgeDays: "", fullyCharged: full)
        }

        /// `locked` stands for the bounds: a free license (the default here,
        /// what an unregistered copy was before the free license) or a paid
        /// one; `license` names the tier outright where a test is about it.
        func monitor(startMonitoring: Bool = false, locked: Bool = true,
                     license: LicenseTier? = nil) -> BatteryMonitor {
            var io = BatteryMonitor.IO()
            io.battery = { self.unreadable ? nil : self.reading() }
            io.lidClosed = { false }
            io.sleepDisabled = {
                self.lock.lock(); defer { self.lock.unlock() }
                return self.held
            }
            io.readKey = { key in
                self.lock.lock(); defer { self.lock.unlock() }
                if key == SMC.keyChargeTerminate { return self.chteMissing ? nil : [self.chte, 0, 0, 0] }
                return [self.chie]
            }
            io.chargeTerminateKey = {
                self.lock.lock(); defer { self.lock.unlock() }
                if self.chteUnansweredProbes > 0 {
                    self.chteUnansweredProbes -= 1
                    return .unknown
                }
                return self.chteMissing ? .missing : .present
            }
            io.nativeLimitClientAvailable = { !self.nativeClientMissing }
            io.registeredNativeLimits = {
                self.lock.lock(); defer { self.lock.unlock() }
                return self.limitsReadable ? self.registered : nil
            }
            io.chargeToFullOverride = { self.chargeToFullOverride }
            io.now = { self.clock }
            io.writeHelper = write
            io.helperInstalled = { self.installed }
            io.helperProtected = { self.installed }
            io.helperAuthorized = { self.authorized }
            io.helperStale = { self.stale }
            io.installHelper = {
                self.installs += 1
                self.lock.lock()
                let prompt = self.installGate
                self.installGate = nil
                self.lock.unlock()
                if let prompt {
                    prompt.entered.signal()
                    guard prompt.release.wait(timeout: .now() + 3) == .success else { return false }
                }
                guard self.installSucceeds else { return false }
                self.authorized = true
                self.installed = true
                self.stale = false
                if self.installRunsItsScript {
                    _ = self.write("restore")
                    _ = self.write("spawn-watchdog:\(ProcessInfo.processInfo.processIdentifier)")
                }
                return true
            }
            io.runAsAdmin = { _ in
                guard let revoke = self.revoke else {
                    XCTFail("Unexpected administrator command")
                    return .failed
                }
                self.lock.lock()
                let prompt = self.revokeGate
                self.revokeGate = nil
                self.lock.unlock()
                if let prompt {
                    prompt.entered.signal()
                    guard prompt.release.wait(timeout: .now() + 3) == .success else { return .cancelled }
                }
                guard revoke != .cancelled else { return .cancelled }
                // The removal script: the helper's restore first, and it
                // stops there when that fails; then this account's sudoers
                // line goes, and the helper itself once no other account
                // is left.
                guard self.write("restore") else { return .failed }
                self.authorized = false
                if revoke == .lastAccount { self.installed = false }
                return .done
            }
            io.setupRefusal = { nil }
            io.competingInstance = { self.competing }
            io.cleanupDaemonBundlePath = { self.bundlePath }
            io.cleanupDaemonRegistered = { _ in self.daemonRegistered }
            io.authenticateOwner = { reason, reply in
                self.prompts.append(reason)
                if let answer = self.ownerAnswer { reply(answer) } else { self.pendingPrompt = reply }
            }
            io.observePowerSource = { handler in
                self.powerSourceHandler = handler
                return { self.powerSourceHandler = nil }
            }
            // A started monitor sets its first update check. None of these
            // tests runs long enough to see it, and an address that exists
            // nowhere keeps it off the real tap if one ever does.
            io.updateFeed = URL(string: "https://updates.test/ampere.rb")!
            return BatteryMonitor(license: license ?? (locked ? .free : .paid), defaults: preferences,
                                  io: io, startMonitoring: startMonitoring)
        }
    }

    private func awaitCondition(_ condition: @escaping () -> Bool,
                                file: StaticString = #filePath, line: UInt = #line) {
        let ready = expectation(for: NSPredicate { _, _ in condition() }, evaluatedWith: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 3), .completed, file: file, line: line)
    }

    private func drainCallbacks() {
        let done = expectation(description: "main queue drained")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { done.fulfill() }
        wait(for: [done], timeout: 3)
    }

    // MARK: - The license (the owner's call, 2026-10-16)

    /// A copy with no license monitors only: at launch no helper is
    /// installed or asked for and nothing is written, whatever Auto Charge
    /// was left set to; the controls are withheld and the status line says
    /// why. A free license registered later takes charge control the way a
    /// takeover from another instance does, with the persisted intent
    /// intact, and keeps the bounds locked; a paid one unlocks them.
    func testAnUnlicensedCopyWritesNothingUntilALicenseIsRegistered() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = hw.monitor(startMonitoring: true, license: .unlicensed)
        drainCallbacks()
        XCTAssertEqual(monitor.chargeControlHold, .unlicensed)
        XCTAssertTrue(monitor.controlsUnavailable)
        XCTAssertEqual(hw.writes, [], "nothing is written without a license")
        XCTAssertEqual(hw.installs, 0, "and no helper is asked for")
        XCTAssertTrue(monitor.autoManageEnabled, "the persisted intent is kept")
        XCTAssertTrue(monitor.chargeBoundsLocked)
        XCTAssertTrue(monitor.keepAwakeLocked)
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes, [], "and stays unwritten poll after poll")
        XCTAssertNotNil(monitor.state, "battery information keeps coming")

        // A free license: charge control is taken with the launch cleanup
        // (between the bounds, so the inhibit) and a watchdog; the bounds
        // stay locked to the default range.
        monitor.licenseTier = .free
        awaitCondition { monitor.chargingPaused }
        drainCallbacks()
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertEqual(hw.writes, ["nodischarge", "inhibit", "spawn-watchdog:\(ProcessInfo.processInfo.processIdentifier)"])
        XCTAssertTrue(monitor.chargeBoundsLocked)
        monitor.chargeLowerBound = 20
        XCTAssertEqual(monitor.chargeLowerBound, BatteryMonitor.defaultChargeLowerBound, "a free license keeps the default range")

        // A paid one unlocks the bounds, and nothing else changes.
        let written = hw.writes.count
        monitor.licenseTier = .paid
        drainCallbacks()
        XCTAssertFalse(monitor.chargeBoundsLocked)
        XCTAssertFalse(monitor.keepAwakeLocked)
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertEqual(hw.writes.count, written, "a paid key writes nothing new")
        monitor.chargeLowerBound = 20
        XCTAssertEqual(monitor.chargeLowerBound, 20)
    }

    /// Losing the license mid-session (the registration lapsed, this Mac
    /// deregistered) puts back what the session had in force, the way
    /// quitting does — one restore, behind any write in flight — and keeps
    /// the persisted intent, so a license registered again resumes exactly
    /// where the copy was.
    func testLosingTheLicenseRestoresSystemDefaults_AndRegisteringResumes() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = hw.monitor(startMonitoring: true, license: .free)
        awaitCondition { monitor.chargingPaused }
        drainCallbacks()
        let pid = ProcessInfo.processInfo.processIdentifier
        XCTAssertEqual(hw.writes, ["nodischarge", "inhibit", "spawn-watchdog:\(pid)"])

        monitor.licenseTier = .unlicensed
        drainCallbacks()
        XCTAssertEqual(monitor.chargeControlHold, .unlicensed)
        XCTAssertEqual(hw.writes.last, "restore", "what the session held is put back at once")
        XCTAssertFalse(monitor.chargingPaused, "the picture follows the restore")
        XCTAssertTrue(monitor.autoManageEnabled, "the intent is kept for the next license")
        XCTAssertEqual(hw.preferences.values["autoManageEnabled"] as? Bool, true)
        let afterRestore = hw.writes.count
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes.count, afterRestore, "on hold, nothing more is written")

        monitor.licenseTier = .free
        awaitCondition { monitor.chargingPaused }
        drainCallbacks()
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertEqual(Array(hw.writes.suffix(3)), ["nodischarge", "inhibit", "spawn-watchdog:\(pid)"],
                       "registered again, the copy takes charge control as it did at launch")
    }

    /// A restore the lapse called for that fails is retried while the hold
    /// lasts, at the launch cleanup's interval; once it lands, nothing more
    /// is written. The restore is queued, not waited for, so each step
    /// lets it land before looking.
    func testAFailedRestoreOnLosingTheLicenseIsRetried() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = hw.monitor(startMonitoring: true, license: .free)
        awaitCondition { monitor.chargingPaused }
        drainCallbacks()
        let restores = { hw.writes.filter { $0 == "restore" }.count }
        hw.fail("restore")
        monitor.licenseTier = .unlicensed
        awaitCondition { restores() == 1 }
        drainCallbacks()
        XCTAssertTrue(monitor.chargingPaused, "a failed restore leaves the picture as it was")
        monitor.refresh()
        drainCallbacks()
        XCTAssertEqual(restores(), 1, "not before the retry interval")
        hw.clock = hw.clock.addingTimeInterval(121)
        monitor.refresh()
        awaitCondition { restores() == 2 }
        drainCallbacks()
        XCTAssertTrue(monitor.chargingPaused, "retried after the interval, and failed again")
        hw.stopFailing("restore")
        hw.clock = hw.clock.addingTimeInterval(121)
        monitor.refresh()
        awaitCondition { restores() == 3 }
        drainCallbacks()
        XCTAssertFalse(monitor.chargingPaused)
        hw.clock = hw.clock.addingTimeInterval(121)
        monitor.refresh()
        drainCallbacks()
        XCTAssertEqual(restores(), 3, "landed: no further restore")
    }

    // MARK: - Administrator prompts (Revoke, and a helper re-grant from the panel)

    /// Waits, with the main queue running, until a gated prompt or helper
    /// call has been reached. A prompt opens from the main queue, once
    /// charge control is frozen for it, so blocking on its gate here would
    /// keep it from ever opening.
    private func awaitEntered(_ gate: Hardware.Gate, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(3)
        while gate.entered.wait(timeout: .now()) != .success {
            guard Date() < deadline else {
                return XCTFail("The gated call was never reached", file: file, line: line)
            }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    /// The Auto Charge switch turned on (the settings window's, through
    /// BatteryMonitor.setAutoManage): the intent first, then the grant,
    /// then a poll.
    private func turnAutoChargeOn(_ monitor: BatteryMonitor) -> XCTestExpectation {
        let answered = expectation(description: "the administrator prompt was answered")
        monitor.setAutoManage(true) { answered.fulfill() }
        return answered
    }

    /// A monitor that manages charging in auto mode at 50% with a charge to
    /// the upper bound running: charging is allowed, and a sleep would
    /// pause it. Four helper calls have been made.
    private func chargingMonitor(_ hw: Hardware) -> BatteryMonitor {
        let monitor = hw.monitor(startMonitoring: true, license: .free)
        awaitCondition { monitor.chargingPaused }
        drainCallbacks()
        monitor.chargeToUpperBound = true
        monitor.refresh()
        awaitCondition { !monitor.chargingPaused }
        drainCallbacks()
        XCTAssertEqual(hw.writes, ["nodischarge", "inhibit", "spawn-watchdog:\(pid)", "allow"])
        return monitor
    }

    /// A monitor that managed charging with Auto Charge on and then had its
    /// admin access revoked from the panel, on a Mac where this was the
    /// helper's last account (the helper is gone) or where another account
    /// keeps it installed. Returns how many helper calls that took.
    private func revokedMonitor(_ hw: Hardware, _ revoke: Hardware.Revoke) -> (monitor: BatteryMonitor, writes: Int) {
        let monitor = hw.monitor(startMonitoring: true, license: .free)
        awaitCondition { monitor.chargingPaused }
        drainCallbacks()
        hw.revoke = revoke
        monitor.removeSudoRule()
        awaitCondition { !monitor.accountAuthorized }
        drainCallbacks()
        XCTAssertEqual(hw.writes.last, "restore", "Revoke restores before it takes the access away")
        XCTAssertFalse(hw.chargingInhibited)
        XCTAssertFalse(monitor.autoManageEnabled, "Revoke turns Auto Charge off")
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertFalse(monitor.adminPromptUp)
        XCTAssertEqual(monitor.isSudoRuleInstalled, revoke == .otherAccountsRemain)
        return (monitor, hw.writes.count)
    }

    /// A password prompt takes as long as the person takes. On the SMC
    /// queue it held up everything that has to land in order behind the
    /// helper's writes: the sleep handler waited for it with the charge
    /// still running, a discharge was not stopped at its target, and
    /// quitting waited out its limit. The prompt now runs elsewhere, and
    /// charge control is frozen first: overrides cleared, a fresh
    /// watchdog, and the charge paused as before a sleep. While the prompt
    /// is up nothing is written, no second prompt opens, and neither sleep
    /// nor wake waits for anything.
    func testRevokeFreezesChargeControlForAsLongAsItsPromptIsUp() {
        let hw = Hardware()
        let monitor = chargingMonitor(hw)
        hw.revoke = .otherAccountsRemain
        let prompt = hw.blockRevoke()
        monitor.removeSudoRule()
        XCTAssertEqual(monitor.chargeControlHold, .adminPrompt, "Frozen from the click")
        XCTAssertTrue(monitor.adminPromptUp)
        awaitEntered(prompt)
        XCTAssertEqual(Array(hw.writes.dropFirst(4)), ["nodischarge", "spawn-watchdog:\(pid)", "inhibit"],
                       "Before the prompt opens: overrides cleared, a fresh watchdog, the charge paused as before a sleep")
        XCTAssertTrue(hw.chargingInhibited)
        XCTAssertTrue(hw.watchdogRunning)
        XCTAssertTrue(monitor.chargeToUpperBound, "The intent is untouched")

        for _ in 0..<3 { monitor.refresh() }
        let asleep = Date()
        monitor.prepareForSleep()
        XCTAssertLessThan(Date().timeIntervalSince(asleep), 1, "The sleep handler does not wait for the prompt")
        monitor.resumeAfterWake()
        monitor.removeSudoRule()
        XCTAssertEqual(monitor.lastError, "Charge control is busy — try revoking access again in a moment")
        var granted: Bool?
        monitor.ensureSudoInstalled { granted = $0 }
        XCTAssertEqual(granted, false, "No second prompt behind the first")
        drainCallbacks()
        XCTAssertEqual(hw.writes.count, 7, "Polls, sleep, wake: nothing is written while the prompt is up")
        XCTAssertEqual(hw.installs, 0)

        prompt.release.signal()
        awaitCondition { !monitor.adminPromptUp }
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.dropFirst(7)), ["restore"], "Answered: the removal restores, and nothing follows it")
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertFalse(monitor.accountAuthorized)
        XCTAssertFalse(monitor.autoManageEnabled)
        XCTAssertFalse(hw.chargingInhibited)
        XCTAssertNil(monitor.lastError)
    }

    /// A cancelled prompt changed nothing, so charge control goes on the
    /// way it does after a sleep: the paused charge is allowed again, and
    /// there is nothing to report.
    func testACancelledRevokeGoesOnAsAfterASleep() {
        let hw = Hardware()
        let monitor = chargingMonitor(hw)
        hw.revoke = .cancelled
        let prompt = hw.blockRevoke()
        monitor.removeSudoRule()
        awaitEntered(prompt)
        XCTAssertTrue(hw.chargingInhibited, "Paused while the prompt is up")
        prompt.release.signal()
        awaitCondition { hw.writes.last == "allow" }
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.dropFirst(4)), ["nodischarge", "spawn-watchdog:\(pid)", "inhibit", "allow"],
                       "The charge resumes, as on wake")
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertFalse(monitor.adminPromptUp)
        XCTAssertTrue(monitor.accountAuthorized)
        XCTAssertTrue(monitor.chargeToUpperBound)
        XCTAssertFalse(monitor.chargingPaused)
        XCTAssertNil(monitor.lastError, "Cancelling is not a failure")
        XCTAssertNil(monitor.recoveryWarning)
    }

    /// Revoke tells a cancelled prompt from a removal that failed by the
    /// error number osascript reports, never by the message, which follows
    /// the system language. The two samples are what osascript prints for
    /// each on macOS 27.
    func testAnAdminPromptOutcomeIsReadFromTheErrorNumber() {
        typealias Monitor = BatteryMonitor
        XCTAssertEqual(Monitor.adminPromptOutcome(status: 0, errorOutput: ""), .done)
        XCTAssertEqual(Monitor.adminPromptOutcome(status: 1, errorOutput: "0:17: execution error: User canceled. (-128)\n"),
                       .cancelled)
        XCTAssertEqual(Monitor.adminPromptOutcome(status: 1, errorOutput: "0:17: execution error: Abgebrochen. (-128)\n"),
                       .cancelled, "The number, not the words")
        XCTAssertEqual(Monitor.adminPromptOutcome(status: 1, errorOutput: "0:39: execution error: boom (3)\n"), .failed)
        XCTAssertEqual(Monitor.adminPromptOutcome(status: 1,
                                                  errorOutput: "0:39: execution error: ERROR: left at (-128) by a script (2)\n"),
                       .failed, "Only the number osascript appends counts")
        XCTAssertEqual(Monitor.adminPromptOutcome(status: 1, errorOutput: ""), .failed,
                       "No verdict is not a cancel: the cleanup retry covers it")
    }

    /// A removal that ran and failed stopped at its restore, which may
    /// have got part-way. Charge control goes on, and the restore joins
    /// the cleanup retry: its warning stands until the retry has landed
    /// and put a fresh watchdog in place.
    func testARevokeWhoseCleanupFailsIsReportedAndRetried() {
        let hw = Hardware()
        let monitor = chargingMonitor(hw)
        hw.revoke = .otherAccountsRemain
        let prompt = hw.blockRevoke()
        monitor.removeSudoRule()
        awaitEntered(prompt)
        hw.fail("restore")
        prompt.release.signal()
        awaitCondition { hw.writes.last == "allow" }
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.dropFirst(7)), ["restore", "allow"], "The removal's restore failed; the charge resumes")
        XCTAssertTrue(monitor.accountAuthorized, "Nothing was removed")
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertEqual(monitor.recoveryWarning, BatteryMonitor.cleanupWarning)
        hw.stopFailing("restore")
        hw.clock = hw.clock.addingTimeInterval(130)
        monitor.refresh()
        awaitCondition { monitor.recoveryWarning == nil }
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.dropFirst(9).prefix(2)), ["nodischarge", "spawn-watchdog:\(pid)"])
        XCTAssertTrue(hw.watchdogRunning)
    }

    /// An active discharge needs watching: it is stopped at the upper
    /// bound by a poll, and no poll writes while a prompt is up. Left
    /// running, it drained the battery for as long as the prompt stayed
    /// open. It is stopped before the prompt opens, and restarted when a
    /// prompt that changed nothing has been answered.
    func testRevokeStopsAnActiveDischargeBeforeItsPromptOpens() {
        let hw = Hardware()
        hw.percentage = 70
        hw.preferences.values["autoDischargeEnabled"] = true
        let monitor = hw.monitor(startMonitoring: true, license: .free)
        awaitCondition { monitor.activeDischarging }
        drainCallbacks()
        XCTAssertTrue(hw.dischargeApplied)
        XCTAssertTrue(hw.sleepOverridden)
        let before = hw.writes.count

        hw.revoke = .cancelled
        let prompt = hw.blockRevoke()
        monitor.removeSudoRule()
        awaitEntered(prompt)
        XCTAssertEqual(Array(hw.writes.dropFirst(before)), ["nodischarge", "spawn-watchdog:\(pid)", "inhibit"])
        XCTAssertFalse(hw.dischargeApplied, "No discharge runs unwatched behind a prompt")
        XCTAssertFalse(hw.sleepOverridden, "And sleep is not kept disabled for it")
        XCTAssertFalse(monitor.activeDischarging)
        // The level the discharge was aiming for is reached and passed
        // while the prompt is up: nothing drains toward it.
        hw.percentage = 55
        for _ in 0..<3 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes.count, before + 3)
        hw.percentage = 70

        prompt.release.signal()
        awaitCondition { monitor.activeDischarging }
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.suffix(2)), ["nodischarge", "discharge:\(pid)"],
                       "Cancelled: the discharge starts again, as it would after a wake")
        XCTAssertTrue(hw.dischargeApplied)
    }

    /// Quitting restores what the freeze left in force, at once: the
    /// prompt is not on the SMC queue for the restore to wait behind.
    func testQuittingWhileAPromptIsUpRestoresWithoutWaitingForIt() {
        let hw = Hardware()
        let monitor = chargingMonitor(hw)
        hw.revoke = .cancelled
        let prompt = hw.blockRevoke()
        monitor.removeSudoRule()
        awaitEntered(prompt)
        XCTAssertTrue(hw.chargingInhibited)
        let started = Date()
        monitor.restoreBeforeTermination()
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "Not the six seconds a restore stuck behind the prompt waited")
        XCTAssertEqual(hw.writes.last, "restore")
        XCTAssertFalse(hw.chargingInhibited)
        XCTAssertFalse(hw.watchdogRunning)
        prompt.release.signal()
        drainCallbacks()
    }

    /// On firmware without CHTE the firmware holds the target on its own,
    /// so there is nothing to stop and nothing to pause: the prompt freezes
    /// the target as it stands, and sleep does not wait for it either.
    func testNativeMode_APromptFreezesTheTargetAsItStands() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = nativeMonitor(hw)
        drainCallbacks()
        let before = hw.writes.count
        hw.revoke = .cancelled
        let prompt = hw.blockRevoke()
        monitor.removeSudoRule()
        awaitEntered(prompt)
        XCTAssertEqual(monitor.chargeControlHold, .adminPrompt)
        for _ in 0..<2 { monitor.refresh() }
        let asleep = Date()
        monitor.prepareForSleep()
        XCTAssertLessThan(Date().timeIntervalSince(asleep), 1, "The sleep handler does not wait for the prompt")
        monitor.resumeAfterWake()
        drainCallbacks()
        XCTAssertEqual(hw.writes.count, before, "Nothing to stop, nothing to pause, and nothing written while the prompt is up")
        XCTAssertEqual(hw.registered, [50])
        prompt.release.signal()
        awaitCondition { !monitor.adminPromptUp }
        drainCallbacks()
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertEqual(hw.writes.count, before, "Cancelled: the target stood all along")
        XCTAssertTrue(monitor.chargingPaused)
    }

    /// A re-grant after Revoke has nothing to freeze: nothing of this
    /// account's is in force and it cannot run the helper. The prompt
    /// still puts charge control on hold, so a poll that comes round while
    /// the password is typed queues nothing behind it, and a second click
    /// opens no second prompt. Granted, the state machine writes its one
    /// inhibit and no health-check repair on top of it.
    func testARegrantPromptHoldsChargeControlAndRefusesASecondPrompt() {
        let hw = Hardware()
        hw.installRunsItsScript = true
        let (monitor, afterRevoke) = revokedMonitor(hw, .otherAccountsRemain)
        let prompt = hw.blockInstall()
        let answered = turnAutoChargeOn(monitor)
        awaitEntered(prompt)
        XCTAssertEqual(monitor.chargeControlHold, .adminPrompt)
        XCTAssertTrue(monitor.adminPromptUp)
        monitor.toggleCharging()
        for _ in 0..<3 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.installs, 1, "One prompt at a time")
        XCTAssertEqual(hw.writes.count, afterRevoke, "Nothing to freeze, and nothing queued while the prompt is up")
        XCTAssertNil(monitor.lastError)

        prompt.release.signal()
        wait(for: [answered], timeout: 3)
        awaitCondition { monitor.chargingPaused }
        drainCallbacks()
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertFalse(monitor.adminPromptUp)
        XCTAssertTrue(monitor.accountAuthorized)
        XCTAssertEqual(Array(hw.writes.dropFirst(afterRevoke)), ["restore", "spawn-watchdog:\(pid)", "inhibit"],
                       "The install's own restore and watchdog, then the state machine's one inhibit, with no repair on top")
        XCTAssertTrue(hw.chargingInhibited)
        XCTAssertNil(monitor.healthWarning)
    }

    /// A helper that still works but has to be replaced (another account
    /// installed a newer one) is the case where a re-grant finds things in
    /// force: they are frozen like before a Revoke, and a cancelled prompt
    /// resumes the charge.
    func testReplacingAStaleHelperFreezesChargeControlAndACancelResumesIt() {
        let hw = Hardware()
        let monitor = chargingMonitor(hw)
        hw.stale = true
        hw.installSucceeds = false
        let prompt = hw.blockInstall()
        var granted: Bool?
        monitor.ensureSudoInstalled { granted = $0 }
        awaitEntered(prompt)
        XCTAssertEqual(Array(hw.writes.dropFirst(4)), ["nodischarge", "spawn-watchdog:\(pid)", "inhibit"])
        XCTAssertTrue(hw.chargingInhibited)
        prompt.release.signal()
        awaitCondition { hw.writes.last == "allow" }
        drainCallbacks()
        XCTAssertEqual(granted, false)
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertFalse(monitor.chargingPaused)
        XCTAssertTrue(monitor.chargeToUpperBound)
    }

    /// The same prompt answered: the setup restored, so charging is allowed
    /// while the picture says held. Charge control goes on as after a
    /// sleep, so the poll that follows the grant re-asserts the hold
    /// itself, and no health check has to find it missing first.
    func testReplacingAStaleHelperWhileHoldingReassertsTheHoldAfterTheGrant() {
        let hw = Hardware()
        hw.installRunsItsScript = true
        let monitor = hw.monitor(startMonitoring: true, license: .free)
        awaitCondition { monitor.chargingPaused }
        drainCallbacks()
        XCTAssertEqual(hw.writes, ["nodischarge", "inhibit", "spawn-watchdog:\(pid)"])
        hw.stale = true
        let answered = expectation(description: "the administrator prompt was answered")
        monitor.ensureSudoInstalled { ok in
            if ok { monitor.refresh() }
            answered.fulfill()
        }
        wait(for: [answered], timeout: 3)
        awaitCondition { hw.writes.count >= 9 }
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.dropFirst(3)),
                       ["nodischarge", "spawn-watchdog:\(pid)", "inhibit", "restore", "spawn-watchdog:\(pid)", "inhibit"],
                       "Frozen, then the setup's restore and watchdog, then the hold again")
        XCTAssertTrue(hw.chargingInhibited)
        XCTAssertTrue(monitor.chargingPaused)
        XCTAssertNotEqual(monitor.lastHealthCheckStatus, "FAIL")
        XCTAssertNil(monitor.healthWarning)
        XCTAssertFalse(hw.stale)
    }

    /// On battery the app is not managing charging, so there is no expected
    /// state to check, and a re-grant there repairs nothing: the inhibit a
    /// check used to write on battery had the state machine believing
    /// charging was allowed at the next plug-in.
    func testRegrantingOnBatteryRunsNoHealthCheck() {
        let hw = Hardware()
        hw.installRunsItsScript = true
        let (monitor, afterRevoke) = revokedMonitor(hw, .lastAccount)
        hw.connected = false
        monitor.refresh()
        let answered = turnAutoChargeOn(monitor)
        wait(for: [answered], timeout: 3)
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.dropFirst(afterRevoke)), ["restore", "spawn-watchdog:\(pid)"],
                       "The install's own restore and watchdog, and no repair")
        XCTAssertFalse(hw.chargingInhibited)
        // Plugged in between the bounds: the state machine holds, as it
        // would have without the re-grant.
        hw.connected = true
        monitor.refresh()
        awaitCondition { monitor.chargingPaused }
        drainCallbacks()
        XCTAssertEqual(hw.writes.last, "inhibit")
        XCTAssertNil(monitor.healthWarning)
    }

    // MARK: - A prompt and sleep

    /// A sleep that begins while a prompt is up has nothing to prepare
    /// (the freeze did it) and does not wait. When the install then lands
    /// on the way into sleep, its setup has restored, so what a sleep
    /// needs is written again, and the health check that follows a grant
    /// does not run: its repair would undo that pause.
    func testAnInstallLandingOnTheWayIntoSleepLeavesTheChargePaused() {
        let hw = Hardware()
        hw.installRunsItsScript = true
        let monitor = chargingMonitor(hw)
        hw.stale = true
        let prompt = hw.blockInstall()
        let answered = expectation(description: "the administrator prompt was answered")
        monitor.ensureSudoInstalled { _ in answered.fulfill() }
        awaitEntered(prompt)
        XCTAssertEqual(hw.writes.last, "inhibit", "Frozen for the prompt")
        let frozen = hw.writes.count
        monitor.prepareForSleep()
        XCTAssertEqual(hw.writes.count, frozen, "The sleep handler returns with nothing to add")
        prompt.release.signal()
        wait(for: [answered], timeout: 3)
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.dropFirst(frozen)), ["restore", "spawn-watchdog:\(pid)", "inhibit"],
                       "The setup restored; the pause is written again, and no repair allows charging after it")
        XCTAssertTrue(hw.chargingInhibited)
        monitor.resumeAfterWake()
        awaitCondition { hw.writes.last == "allow" }
        XCTAssertTrue(monitor.chargeToUpperBound, "Wake resumes the charge")
    }

    /// The same on firmware without CHTE: the setup's restore released the
    /// macOS charge limit, and the target is handed back before sleep.
    func testNativeMode_AnInstallLandingOnTheWayIntoSleepLeavesTheTargetInForce() {
        let hw = Hardware()
        hw.percentage = 50
        hw.installRunsItsScript = true
        let monitor = nativeMonitor(hw)
        drainCallbacks()
        XCTAssertEqual(hw.registered, [50])
        hw.stale = true
        let prompt = hw.blockInstall()
        let answered = expectation(description: "the administrator prompt was answered")
        monitor.ensureSudoInstalled { _ in answered.fulfill() }
        awaitEntered(prompt)
        let frozen = hw.writes.count
        monitor.prepareForSleep()
        XCTAssertEqual(hw.writes.count, frozen)
        prompt.release.signal()
        wait(for: [answered], timeout: 3)
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.dropFirst(frozen)), ["restore", "spawn-watchdog:\(pid)", "native-limit:50"],
                       "The setup's restore released the limit; the hold is handed back before sleep")
        XCTAssertEqual(hw.registered, [50])
        monitor.resumeAfterWake()
        drainCallbacks()
        XCTAssertEqual(hw.writes.filter { $0 == "native-limit:50" }.count, 2,
                       "Once at launch, once before sleep; wake finds the target current")
        XCTAssertTrue(monitor.chargingPaused)
        XCTAssertTrue(monitor.accountAuthorized)
    }

    // MARK: - A prompt and the license

    /// A monitor in manual mode, charging, whose helper has to be replaced,
    /// with Auto Charge just turned on: the password prompt is up, and
    /// charge control was frozen for it. Six helper calls have been made:
    /// the launch cleanup's three and the freeze's three.
    private func monitorWithTheAdminPromptUp(_ hw: Hardware) -> (monitor: BatteryMonitor, prompt: Hardware.Gate,
                                                                 answered: XCTestExpectation) {
        hw.preferences.values["autoManageEnabled"] = false
        hw.installRunsItsScript = true
        let monitor = hw.monitor(startMonitoring: true, license: .free)
        drainCallbacks()
        XCTAssertEqual(hw.writes, ["nodischarge", "allow", "spawn-watchdog:\(pid)"])
        hw.stale = true
        let prompt = hw.blockInstall()
        let answered = turnAutoChargeOn(monitor)
        awaitEntered(prompt)
        XCTAssertEqual(Array(hw.writes.dropFirst(3)), ["nodischarge", "spawn-watchdog:\(pid)", "inhibit"])
        return (monitor, prompt, answered)
    }

    /// The copy can lose its license while a prompt is up. The restore the
    /// hold calls for lands at once: the prompt is not on the SMC queue
    /// for it to wait behind, and the main queue never waited either way.
    /// When the install then lands, its completion must not act as if the
    /// copy still managed charging: the health check it used to run found
    /// Auto Charge on with charging allowed and wrote an inhibit after the
    /// restore, and quitting restores nothing on a license hold. What the
    /// install's setup started, the watchdog, is put back instead.
    func testALicenseLostWhileAPromptIsUp_IsPutBackAtOnceAndTheInstallAfterIt() {
        let hw = Hardware()
        let (monitor, prompt, answered) = monitorWithTheAdminPromptUp(hw)
        monitor.licenseTier = .unlicensed
        XCTAssertEqual(monitor.chargeControlHold, .unlicensed, "The license hold replaces the prompt's")
        awaitCondition { hw.writes.last == "restore" }
        drainCallbacks()
        XCTAssertEqual(hw.writes.count, 7, "The frozen state is put back with the prompt still up")
        XCTAssertFalse(hw.chargingInhibited)
        XCTAssertFalse(hw.watchdogRunning)
        XCTAssertTrue(monitor.adminPromptUp)

        prompt.release.signal()
        wait(for: [answered], timeout: 3)
        awaitCondition { hw.writes.count >= 10 }
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.dropFirst(7)), ["restore", "spawn-watchdog:\(pid)", "restore"],
                       "The install's own restore and watchdog, then the restore that puts them back, and nothing after it")
        XCTAssertFalse(hw.chargingInhibited, "No health-check repair may inhibit charging on a license hold")
        XCTAssertFalse(hw.watchdogRunning)
        XCTAssertFalse(monitor.adminPromptUp)
        XCTAssertTrue(monitor.accountAuthorized, "The grant itself is a fact")
        XCTAssertTrue(monitor.autoManageEnabled, "The intent is kept for the next license")
        XCTAssertNil(monitor.healthWarning)
        let settled = hw.writes.count
        for _ in 0..<5 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes.count, settled, "On hold, nothing more is written")
        monitor.restoreBeforeTermination()
        XCTAssertEqual(hw.writes.count, settled, "Nothing of ours is in force, so quitting has nothing to put back")
    }

    /// Where the account lost its sudoers line without the app having been
    /// told, the hold's restore fails for want of access, as the freeze
    /// did. It is not left to its two-minute retry once the grant lands:
    /// the install is put back, and the restore with it, at once.
    func testARestoreTheHoldCouldNotRunIsRunWhenTheGrantLands() {
        let hw = Hardware()
        hw.preferences.values["autoManageEnabled"] = false
        hw.installRunsItsScript = true
        let monitor = hw.monitor(startMonitoring: true, license: .free)
        drainCallbacks()
        hw.authorized = false
        let prompt = hw.blockInstall()
        let answered = turnAutoChargeOn(monitor)
        awaitEntered(prompt)
        monitor.licenseTier = .unlicensed
        awaitCondition { hw.writes.last == "restore" }
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.dropFirst(3)), ["nodischarge", "inhibit", "restore"],
                       "Refused one and all: this account cannot run the helper yet")
        prompt.release.signal()
        wait(for: [answered], timeout: 3)
        awaitCondition { hw.writes.count >= 9 }
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.dropFirst(6)), ["restore", "spawn-watchdog:\(pid)", "restore"])
        XCTAssertFalse(hw.watchdogRunning)
        XCTAssertFalse(hw.chargingInhibited)
        hw.clock = hw.clock.addingTimeInterval(130)
        monitor.refresh()
        drainCallbacks()
        XCTAssertEqual(hw.writes.count, 9, "Landed: nothing left for the retry")
    }

    /// After Revoke nothing of this account's is in force (the removal
    /// restores first) and the account can no longer run the helper, even
    /// where another account keeps it installed. A license lost in that
    /// state has nothing to put back: no restore is attempted, and none is
    /// retried every two minutes for as long as the hold lasts.
    func testLosingTheLicenseAfterRevokeAttemptsNoRestore() {
        for revoke in [Hardware.Revoke.lastAccount, .otherAccountsRemain] {
            let hw = Hardware()
            let (monitor, afterRevoke) = revokedMonitor(hw, revoke)
            monitor.licenseTier = .unlicensed
            drainCallbacks()
            XCTAssertEqual(monitor.chargeControlHold, .unlicensed)
            hw.clock = hw.clock.addingTimeInterval(121)
            monitor.refresh()
            drainCallbacks()
            XCTAssertEqual(hw.writes.count, afterRevoke, "Nothing to put back, and no access to do it with (\(revoke))")
            monitor.restoreBeforeTermination()
            XCTAssertEqual(hw.writes.count, afterRevoke, "\(revoke)")
        }
    }

    /// Revoke, then Auto Charge turned on again, and the license lapses
    /// with that password prompt still up. There is nothing to restore
    /// (this account holds no access), and the install that lands on the
    /// hold is put back the way the hold puts everything back, with no
    /// health-check repair. Registering again takes charge control as at
    /// launch.
    func testALicenseLostWhileRegrantingAfterRevoke_TheInstallLandingOnTheHoldIsPutBack() {
        for revoke in [Hardware.Revoke.lastAccount, .otherAccountsRemain] {
            let hw = Hardware()
            hw.installRunsItsScript = true
            let (monitor, afterRevoke) = revokedMonitor(hw, revoke)
            let prompt = hw.blockInstall()
            let answered = turnAutoChargeOn(monitor)
            awaitEntered(prompt)
            monitor.licenseTier = .unlicensed
            XCTAssertEqual(monitor.chargeControlHold, .unlicensed)
            drainCallbacks()
            XCTAssertEqual(hw.writes.count, afterRevoke, "Nothing to put back while the prompt is up (\(revoke))")
            prompt.release.signal()
            wait(for: [answered], timeout: 3)
            awaitCondition { hw.writes.count >= afterRevoke + 3 }
            drainCallbacks()
            XCTAssertEqual(Array(hw.writes.dropFirst(afterRevoke)), ["restore", "spawn-watchdog:\(pid)", "restore"],
                           "The install's own restore and watchdog, then the restore that puts them back (\(revoke))")
            XCTAssertFalse(hw.watchdogRunning, "\(revoke)")
            XCTAssertFalse(hw.chargingInhibited, "No health-check repair on a license hold (\(revoke))")
            XCTAssertNil(monitor.healthWarning)
            XCTAssertTrue(monitor.accountAuthorized, "The grant itself is a fact")
            XCTAssertTrue(monitor.autoManageEnabled, "The intent is kept for the next license")
            let settled = hw.writes.count
            for _ in 0..<5 { monitor.refresh() }
            drainCallbacks()
            XCTAssertEqual(hw.writes.count, settled, "On hold, nothing more is written (\(revoke))")

            monitor.licenseTier = .free
            awaitCondition { monitor.chargingPaused }
            drainCallbacks()
            XCTAssertNil(monitor.chargeControlHold)
            XCTAssertEqual(hw.installs, 1, "The helper is in place: registering asks for no password")
            XCTAssertEqual(Array(hw.writes.suffix(3)), ["nodischarge", "inhibit", "spawn-watchdog:\(pid)"],
                           "Registered again, the copy takes charge control as at launch, Auto Charge on (\(revoke))")
        }
    }

    /// A license registered again while the prompt is still up. The
    /// takeover needs the very grant that prompt is asking for, so it
    /// waits for the answer instead of opening a second prompt behind the
    /// first; the hold stands meanwhile and says what it is waiting for.
    /// Answered, the takeover follows without another prompt.
    func testRegisteringAgainWhileAPromptIsUp_TakesChargeControlOnceItIsAnswered() {
        let hw = Hardware()
        let (monitor, prompt, answered) = monitorWithTheAdminPromptUp(hw)
        monitor.licenseTier = .unlicensed
        XCTAssertFalse(monitor.chargeControlResuming)
        awaitCondition { hw.writes.last == "restore" }
        monitor.licenseTier = .free
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(monitor.chargeControlHold, .unlicensed, "The takeover waits for the prompt; the hold stands")
        XCTAssertTrue(monitor.chargeControlResuming, "And the status line names the prompt, not a missing license")
        XCTAssertEqual(hw.writes.count, 7, "Polls meanwhile neither take over nor write")
        XCTAssertEqual(hw.installs, 1, "No second prompt behind the first")

        prompt.release.signal()
        wait(for: [answered], timeout: 3)
        awaitCondition { monitor.chargeControlHold == nil && monitor.chargingPaused }
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.dropFirst(7)),
                       ["restore", "spawn-watchdog:\(pid)", "nodischarge", "inhibit", "spawn-watchdog:\(pid)"],
                       "The install, then the takeover's cleanup, with no restore in between: the license is back")
        XCTAssertEqual(hw.installs, 1, "The grant the takeover needs is the one the prompt gave")
        XCTAssertFalse(monitor.chargeControlResuming)
        XCTAssertTrue(hw.watchdogRunning)
        XCTAssertTrue(hw.chargingInhibited, "Auto Charge on, between the bounds")
    }

    /// The license can go again before the prompt is answered. Nothing is
    /// taken over, and the install that lands on the hold is put back.
    func testALicenseGoneAgainBeforeThePromptIsAnsweredTakesNothingOver() {
        let hw = Hardware()
        let (monitor, prompt, answered) = monitorWithTheAdminPromptUp(hw)
        monitor.licenseTier = .unlicensed
        monitor.licenseTier = .free
        monitor.licenseTier = .unlicensed
        XCTAssertFalse(monitor.chargeControlResuming)
        awaitCondition { hw.writes.last == "restore" }
        prompt.release.signal()
        wait(for: [answered], timeout: 3)
        awaitCondition { hw.writes.count >= 10 }
        drainCallbacks()
        XCTAssertEqual(monitor.chargeControlHold, .unlicensed)
        XCTAssertEqual(Array(hw.writes.dropFirst(6)), ["restore", "restore", "spawn-watchdog:\(pid)", "restore"])
        XCTAssertFalse(hw.watchdogRunning)
        XCTAssertFalse(hw.chargingInhibited)
        let settled = hw.writes.count
        for _ in 0..<3 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes.count, settled, "On hold, nothing more is written")
    }

    /// A takeover that comes due as the Mac goes to sleep waits for wake,
    /// as it would have with the lid closed a moment earlier: its cleanup
    /// is no pre-sleep pause, and the sleep handler has already run.
    func testATakeoverDueAsTheMacGoesToSleepWaitsForWake() {
        let hw = Hardware()
        let monitor = hw.monitor(startMonitoring: true, license: .unlicensed)
        drainCallbacks()
        monitor.licenseTier = .free
        monitor.prepareForSleep()
        drainCallbacks()
        XCTAssertEqual(hw.writes, [], "No takeover, and none of its cleanup, on the way into sleep")
        XCTAssertEqual(monitor.chargeControlHold, .unlicensed)
        monitor.resumeAfterWake()
        awaitCondition { monitor.chargingPaused }
        drainCallbacks()
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertEqual(hw.writes, ["nodischarge", "inhibit", "spawn-watchdog:\(pid)"])
    }

    /// Keep Awake is a paid feature: a session ends the moment the copy
    /// loses the paid license, none can be started without one, and a
    /// session persisted by a paid copy is not resumed by a copy that has
    /// since lost it — while a paid copy resumes it as before, so an
    /// existing paying user sees no change.
    func testKeepAwakeNeedsThePaidLicense() {
        let hw = Hardware()
        let monitor = hw.monitor(license: .paid)
        monitor.setKeepAwake(true)
        XCTAssertTrue(monitor.keepAwakeEnabled)
        monitor.licenseTier = .free
        XCTAssertFalse(monitor.keepAwakeEnabled, "the session ends with the paid license")
        XCTAssertEqual(hw.preferences.values["keepAwakeEnabled"] as? Bool, false)
        monitor.setKeepAwake(true)
        XCTAssertFalse(monitor.keepAwakeEnabled, "and none starts without it")
        monitor.licenseTier = .paid
        monitor.setKeepAwake(true)
        XCTAssertTrue(monitor.keepAwakeEnabled, "a paid key again: as before")
        monitor.setKeepAwake(false)

        // Persisted on by a paid copy: the registration lapsed while the app
        // was not running, or the update brought the lock to an unregistered
        // copy.
        hw.preferences.values["keepAwakeEnabled"] = true
        hw.preferences.values["keepAwakeDisplay"] = true
        let paid = hw.monitor(license: .paid)
        XCTAssertTrue(paid.keepAwakeEnabled, "a paid copy resumes its session")
        XCTAssertTrue(paid.keepAwakeDisplay)
        hw.preferences.values["keepAwakeEnabled"] = true
        hw.preferences.values["keepAwakeDisplay"] = true
        let locked = hw.monitor(license: .free)
        XCTAssertFalse(locked.keepAwakeEnabled, "a copy without the paid license does not")
        XCTAssertFalse(locked.keepAwakeDisplay)
        XCTAssertEqual(hw.preferences.values["keepAwakeEnabled"] as? Bool, false, "and persists the negation")
        XCTAssertEqual(hw.preferences.values["keepAwakeDisplay"] as? Bool, false)
    }

    /// A free license inside its first month (the owner's call, 2026-12-31)
    /// has both things a paid key adds: the bounds move and Keep Awake runs,
    /// and a relaunch inside the month keeps the range and the session. The
    /// month's end is the tier going to the plain free one: the bounds are
    /// back at the defaults and the session has ended at once, charge
    /// control itself goes on untouched, and a launch after the month runs
    /// the defaults too, whatever range the month left saved.
    func testAFreeLicensesFirstMonthHasBothPaidFeatures_AndItsEndTakesThemBack() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = hw.monitor(startMonitoring: true, license: .freeFull)
        awaitCondition { monitor.chargingPaused }
        drainCallbacks()
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertFalse(monitor.chargeBoundsLocked)
        XCTAssertFalse(monitor.keepAwakeLocked)
        monitor.chargeLowerBound = 20
        monitor.chargeUpperBound = 80
        XCTAssertEqual(monitor.chargeLowerBound, 20)
        XCTAssertEqual(monitor.chargeUpperBound, 80)
        monitor.setKeepAwake(true)
        XCTAssertTrue(monitor.keepAwakeEnabled)

        // A relaunch inside the month: the range and the session are kept.
        let relaunched = hw.monitor(license: .freeFull)
        XCTAssertEqual(relaunched.chargeLowerBound, 20)
        XCTAssertEqual(relaunched.chargeUpperBound, 80)
        XCTAssertTrue(relaunched.keepAwakeEnabled)
        XCTAssertFalse(relaunched.chargeBoundsLocked)

        // The month's last day is over.
        let written = hw.writes.count
        monitor.licenseTier = .free
        drainCallbacks()
        XCTAssertTrue(monitor.chargeBoundsLocked)
        XCTAssertTrue(monitor.keepAwakeLocked)
        XCTAssertEqual(monitor.chargeLowerBound, BatteryMonitor.defaultChargeLowerBound)
        XCTAssertEqual(monitor.chargeUpperBound, BatteryMonitor.defaultChargeUpperBound)
        XCTAssertEqual(hw.preferences.values["chargeLowerBound"] as? Int, BatteryMonitor.defaultChargeLowerBound)
        XCTAssertEqual(hw.preferences.values["chargeUpperBound"] as? Int, BatteryMonitor.defaultChargeUpperBound)
        XCTAssertFalse(monitor.keepAwakeEnabled, "the session ends with the month")
        XCTAssertEqual(hw.preferences.values["keepAwakeEnabled"] as? Bool, false)
        XCTAssertNil(monitor.chargeControlHold, "charge control goes on: the free license does")
        XCTAssertTrue(monitor.autoManageEnabled)
        XCTAssertEqual(hw.writes.count, written, "at 50%, between both ranges, nothing new is written")
        monitor.chargeLowerBound = 20
        XCTAssertEqual(monitor.chargeLowerBound, BatteryMonitor.defaultChargeLowerBound, "and the bounds stay put")
        monitor.setKeepAwake(true)
        XCTAssertFalse(monitor.keepAwakeEnabled)

        // The month ran out while the app was not running: the launch
        // after it starts on the defaults and resumes no session.
        hw.preferences.values["chargeLowerBound"] = 20
        hw.preferences.values["chargeUpperBound"] = 80
        hw.preferences.values["keepAwakeEnabled"] = true
        let after = hw.monitor(license: .free)
        XCTAssertEqual(after.chargeLowerBound, BatteryMonitor.defaultChargeLowerBound)
        XCTAssertEqual(after.chargeUpperBound, BatteryMonitor.defaultChargeUpperBound)
        XCTAssertFalse(after.keepAwakeEnabled)

        // A paid key registered during the month changes nothing that is
        // set: both tiers unlock the same two things.
        let kept = Hardware()
        let upgraded = kept.monitor(license: .freeFull)
        upgraded.chargeLowerBound = 30
        upgraded.setKeepAwake(true)
        upgraded.licenseTier = .paid
        XCTAssertEqual(upgraded.chargeLowerBound, 30)
        XCTAssertTrue(upgraded.keepAwakeEnabled)
        upgraded.setKeepAwake(false)
    }

    /// Charge to Full started on top of a charge to the upper bound (armed by
    /// rule 1 at a plug-in below the lower bound, or by its toggle) and
    /// cancelled between the bounds: the cancel clears the earlier intent
    /// too, so the inhibit holds. Left armed, the cycle after the inhibit
    /// would allow again and charging would resume toward the upper bound.
    func testCancelFullChargeClearsAnEarlierChargeToUpper() {
        let hw = Hardware(), monitor = hw.monitor()
        monitor.chargeToUpperBound = true
        monitor.setChargeToFull(true)
        drainCallbacks()
        XCTAssertEqual(hw.writes, [], "charging is already allowed; the full charge only raises the target")
        monitor.setChargeToFull(false)
        awaitCondition { monitor.chargingPaused && hw.writes.count >= 1 }
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes, ["inhibit"])
        XCTAssertTrue(monitor.chargingPaused)
        XCTAssertFalse(monitor.chargeToUpperBound)
        XCTAssertFalse(monitor.chargeToFull)
        XCTAssertEqual(hw.preferences.values["chargeToUpperBound"] as? Bool, false)
    }

    func testCancelFullChargeWhileAllowIsInFlight() {
        let hw = Hardware(), monitor = hw.monitor()
        monitor.chargingPaused = true
        let gate = hw.blockNext("allow")
        monitor.setChargeToFull(true)
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        monitor.setChargeToFull(false)
        gate.release.signal()
        awaitCondition { monitor.chargingPaused && hw.writes.count >= 2 }
        XCTAssertFalse(monitor.chargeToFull)
        XCTAssertEqual(hw.writes, ["allow", "inhibit"])
        XCTAssertEqual(hw.preferences.values["chargeToFull"] as? Bool, false)
    }

    func testCancelChargeToUpperWhileAllowIsInFlight() {
        let hw = Hardware(), monitor = hw.monitor()
        monitor.chargingPaused = true
        let gate = hw.blockNext("allow")
        monitor.chargeToUpperBound = true
        monitor.refresh()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        monitor.chargeToUpperBound = false
        monitor.inhibitCharging()
        gate.release.signal()
        awaitCondition { monitor.chargingPaused && hw.writes.count >= 2 }
        XCTAssertFalse(monitor.chargeToUpperBound)
        XCTAssertEqual(hw.writes, ["allow", "inhibit"])
    }

    func testUnplugAndReconnectDuringAllowDoesNotResurrectFullCharge() {
        let hw = Hardware(), monitor = hw.monitor()
        monitor.chargingPaused = true
        let gate = hw.blockNext("allow")
        monitor.setChargeToFull(true)
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        hw.connected = false
        monitor.refresh()
        hw.connected = true
        monitor.refresh()
        gate.release.signal()
        awaitCondition { monitor.chargingPaused && hw.writes.count >= 2 }
        XCTAssertFalse(monitor.chargeToFull)
        XCTAssertEqual(hw.writes, ["allow", "inhibit"])
    }

    func testDisableAutoWhileInhibitIsInFlightResumesManualCharging() {
        let hw = Hardware(), monitor = hw.monitor()
        let gate = hw.blockNext("inhibit")
        monitor.refresh()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        monitor.autoManageEnabled = false
        monitor.refresh()
        gate.release.signal()
        awaitCondition { !monitor.chargingPaused && hw.writes.count >= 2 }
        XCTAssertEqual(hw.writes, ["inhibit", "allow"])
    }

    func testNewFullChargeRequestSurvivesAnEarlierInhibit() {
        let hw = Hardware(), monitor = hw.monitor()
        let gate = hw.blockNext("inhibit")
        monitor.refresh()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        monitor.setChargeToFull(true)
        gate.release.signal()
        awaitCondition { !monitor.chargingPaused && hw.writes.count >= 2 }
        XCTAssertTrue(monitor.chargeToFull)
        XCTAssertEqual(hw.writes, ["inhibit", "allow"])
    }

    func testSleepWaitsForPendingAllowAndInhibitsLastUntilWake() {
        let hw = Hardware(), monitor = hw.monitor()
        monitor.chargingPaused = true
        let gate = hw.blockNext("allow")
        monitor.chargeToUpperBound = true
        monitor.refresh()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) { gate.release.signal() }
        monitor.prepareForSleep()
        XCTAssertEqual(hw.writes, ["allow", "inhibit"])
        drainCallbacks()
        monitor.refresh()
        XCTAssertEqual(hw.writes, ["allow", "inhibit"], "Callbacks cannot undo the sleep pause")
        monitor.resumeAfterWake()
        awaitCondition { hw.writes.count == 3 }
        XCTAssertEqual(hw.writes.last, "allow")
        XCTAssertTrue(monitor.chargeToUpperBound)
    }

    func testWakeBeforeEarlierCompletionStillReassertsCharging() {
        let hw = Hardware(), monitor = hw.monitor()
        monitor.chargingPaused = true
        monitor.chargeToUpperBound = true
        monitor.refresh()
        monitor.prepareForSleep() // drains writes; the main callback is still queued
        monitor.resumeAfterWake()
        awaitCondition { hw.writes.count == 3 }
        XCTAssertEqual(hw.writes, ["allow", "inhibit", "allow"])
    }

    func testFullChargeContinuesThroughSleep() {
        let hw = Hardware(), monitor = hw.monitor()
        monitor.chargingPaused = true
        monitor.setChargeToFull(true)
        awaitCondition { !monitor.chargingPaused }
        monitor.prepareForSleep()
        XCTAssertEqual(hw.writes, ["allow", "allow"])
        monitor.resumeAfterWake()
        awaitCondition { hw.writes.count == 3 }
        XCTAssertEqual(hw.writes, ["allow", "allow", "allow"])
        XCTAssertTrue(monitor.chargeToFull)
    }

    func testFullChargeRequestedDuringInhibitIsAllowedBeforeSleep() {
        let hw = Hardware(), monitor = hw.monitor()
        let gate = hw.blockNext("inhibit")
        monitor.refresh()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        monitor.setChargeToFull(true)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) { gate.release.signal() }
        monitor.prepareForSleep()
        drainCallbacks()
        XCTAssertEqual(hw.writes, ["inhibit", "allow"])
        XCTAssertTrue(monitor.chargeToFull)
    }

    func testAutoDisabledDuringInhibitResumesBeforeSleep() {
        let hw = Hardware(), monitor = hw.monitor()
        let gate = hw.blockNext("inhibit")
        monitor.refresh()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        monitor.autoManageEnabled = false
        monitor.refresh()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) { gate.release.signal() }
        monitor.prepareForSleep()
        drainCallbacks()
        XCTAssertEqual(hw.writes, ["inhibit", "allow"])
    }

    func testQuitRestoresAfterAnInFlightWriteAndKeepsPersistedIntent() {
        let hw = Hardware(), monitor = hw.monitor()
        monitor.chargingPaused = true
        let gate = hw.blockNext("allow")
        monitor.setChargeToFull(true)
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) { gate.release.signal() }
        monitor.restoreBeforeTermination()
        drainCallbacks()
        monitor.refresh()
        XCTAssertEqual(hw.writes, ["allow", "restore"])
        XCTAssertEqual(hw.preferences.values["chargeToFull"] as? Bool, true)
    }

    func testFailedPauseDuringWakeDoesNotRetryContinuously() {
        let hw = Hardware()
        hw.preferences.values["autoManageEnabled"] = false
        let monitor = hw.monitor()
        hw.fail("inhibit")
        let gate = hw.blockNext("inhibit")
        monitor.toggleCharging()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) { gate.release.signal() }
        monitor.prepareForSleep()
        monitor.resumeAfterWake()
        awaitCondition { hw.writes.count >= 3 }
        drainCallbacks()
        XCTAssertEqual(hw.writes, ["inhibit", "inhibit", "allow"],
                       "One attempt for the request and one pre-sleep pause; the failed request is dropped, so wake re-asserts the unpaused state")
        XCTAssertNotNil(monitor.lastError)
        XCTAssertFalse(monitor.chargingPaused)
    }

    func testFailedManualRequestIsNotRetriedOnLaterPolls() {
        let hw = Hardware()
        hw.preferences.values["autoManageEnabled"] = false
        let monitor = hw.monitor()
        monitor.toggleCharging()
        awaitCondition { monitor.chargingPaused }
        hw.fail("allow")
        monitor.toggleCharging()
        awaitCondition { monitor.lastError != nil }
        for _ in 0..<3 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes, ["inhibit", "allow"])
        XCTAssertTrue(monitor.chargingPaused)
    }

    /// The Auto Charge toggle's rollback after a cancelled admin prompt
    /// turns auto-manage off with no usable helper. That must not queue a
    /// resume: it could never succeed, and each attempt would replace the
    /// accurate error with advice to revoke access the app does not have.
    func testCancelledAdminPromptDuringEnableQueuesNoResume() {
        let hw = Hardware()
        hw.installed = false
        let monitor = hw.monitor()
        monitor.autoManageEnabled = false
        monitor.lastError = "Admin access required for auto charge"
        for _ in 0..<3 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes, [])
        XCTAssertEqual(monitor.lastError, "Admin access required for auto charge")
    }

    func testWakeDuringHealthRepairStillReassertsAfterSleep() {
        let hw = Hardware(), monitor = hw.monitor()
        monitor.chargingPaused = true
        hw.resetChargingKey()
        let gate = hw.blockNext("inhibit")
        for _ in 0..<5 { monitor.refresh() }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) { gate.release.signal() }
        monitor.prepareForSleep()
        monitor.resumeAfterWake()
        awaitCondition { hw.writes.count >= 3 }
        XCTAssertEqual(hw.writes, ["inhibit", "inhibit", "inhibit"])
    }

    func testFullChargeRequestedDuringHealthRepairStartsAfterItCompletes() {
        let hw = Hardware(), monitor = hw.monitor()
        monitor.chargingPaused = true
        hw.resetChargingKey()
        let gate = hw.blockNext("inhibit")
        for _ in 0..<5 { monitor.refresh() }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        monitor.setChargeToFull(true)
        gate.release.signal()
        awaitCondition { !monitor.chargingPaused && hw.writes.count >= 2 }
        XCTAssertEqual(hw.writes, ["inhibit", "allow"])
        XCTAssertTrue(monitor.chargeToFull)
    }

    func testFullBatteryBelowLowerBoundSettlesAndHealthCheckDoesNotReopenIt() {
        let hw = Hardware()
        hw.percentage = 94
        hw.full = true
        hw.preferences.values["chargeLowerBound"] = 95
        hw.preferences.values["chargeUpperBound"] = 100
        let monitor = hw.monitor(locked: false)
        monitor.chargeToUpperBound = true
        monitor.refresh()
        awaitCondition { monitor.chargingPaused }
        for _ in 0..<5 { monitor.refresh() }
        drainCallbacks()
        XCTAssertFalse(monitor.chargeToUpperBound)
        XCTAssertFalse(monitor.sleepHoldActive)
        XCTAssertEqual(hw.writes, ["inhibit"])
        XCTAssertEqual(monitor.lastHealthCheckStatus, "pass")
    }

    func testSleepHoldWaitsForAWatchdogAndRetriesTheSpawn() {
        let hw = Hardware()
        hw.percentage = 30
        let spawn = "spawn-watchdog:\(pid)"
        hw.fail(spawn)
        let monitor = hw.monitor(startMonitoring: true)
        awaitCondition { hw.writes.count >= 4 }
        drainCallbacks()
        XCTAssertEqual(hw.writes, ["nodischarge", "allow", spawn, spawn],
                       "The launch spawn failed: the hold retries it once, then waits rather than block sleep with no crash net")
        XCTAssertTrue(monitor.chargeToUpperBound)
        XCTAssertFalse(monitor.sleepHoldActive)
        hw.stopFailing(spawn)
        monitor.refresh()
        awaitCondition { hw.writes.contains("hold-sleep") }
        XCTAssertEqual(Array(hw.writes.suffix(2)), [spawn, "hold-sleep"])
        XCTAssertTrue(monitor.sleepHoldActive)
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes.count, 6, "A running watchdog is not spawned again")
    }

    /// The hold's "spawn first" decision reads this table, so a wrong entry
    /// means either a hold with no crash net or a duplicate watchdog.
    func testWatchdogTrackingFollowsTheHelperCommands() {
        XCTAssertEqual(BatteryMonitor.watchdogSpawned(after: "spawn-watchdog:42", ok: true), true)
        XCTAssertEqual(BatteryMonitor.watchdogSpawned(after: "spawn-watchdog:42", ok: false), false)
        XCTAssertEqual(BatteryMonitor.watchdogSpawned(after: "discharge:42", ok: true), true,
                       "The discharge command spawns its own watchdog")
        XCTAssertEqual(BatteryMonitor.watchdogSpawned(after: "discharge:42", ok: false), false,
                       "A failed discharge rolls its watchdog back; the preceding nodischarge retired the old one")
        XCTAssertEqual(BatteryMonitor.watchdogSpawned(after: "nodischarge", ok: true), false)
        XCTAssertEqual(BatteryMonitor.watchdogSpawned(after: "restore", ok: true), false)
        XCTAssertNil(BatteryMonitor.watchdogSpawned(after: "nodischarge", ok: false),
                     "Watchdogs are retired last, so a failed restore leaves them running")
        XCTAssertNil(BatteryMonitor.watchdogSpawned(after: "restore", ok: false))
        for untouched in ["inhibit", "allow", "hold-sleep", "release-sleep-hold", "native-limit:60",
                          "native-limit-release", "register-daemon:/Applications/Ampere.app"] {
            XCTAssertNil(BatteryMonitor.watchdogSpawned(after: untouched, ok: true), untouched)
            XCTAssertNil(BatteryMonitor.watchdogSpawned(after: untouched, ok: false), untouched)
        }
    }

    func testSleepHoldNeedsNoSpawnWhenTheLaunchWatchdogIsRunning() {
        let hw = Hardware()
        hw.percentage = 30
        let monitor = hw.monitor(startMonitoring: true)
        awaitCondition { hw.writes.contains("hold-sleep") }
        XCTAssertEqual(hw.writes, ["nodischarge", "allow", "spawn-watchdog:\(pid)", "hold-sleep"])
        XCTAssertTrue(monitor.sleepHoldActive)
    }

    /// The hold is what keeps a below-lower charge from running past the
    /// upper bound in sleep. While the helper refuses it, the status line
    /// says so, and a sleep that begins anyway pauses the charge like one
    /// between the bounds; wake resumes it and tries the hold again.
    func testASleepHoldTheHelperRefusedWarnsAndPausesTheChargeAtSleep() {
        let hw = Hardware()
        hw.percentage = 30
        hw.fail("hold-sleep")
        let monitor = hw.monitor(startMonitoring: true)
        awaitCondition { hw.writes.contains("hold-sleep") }
        drainCallbacks()
        XCTAssertEqual(hw.writes, ["nodischarge", "allow", "spawn-watchdog:\(pid)", "hold-sleep"])
        XCTAssertTrue(monitor.chargeToUpperBound)
        XCTAssertFalse(monitor.sleepHoldActive)
        XCTAssertEqual(monitor.recoveryWarning, BatteryMonitor.sleepHoldFailedWarning)
        // The lid closes before the retry: the Mac sleeps, so the charge
        // pauses rather than charging to full with nobody awake.
        monitor.prepareForSleep()
        XCTAssertEqual(hw.writes.last, "inhibit")
        XCTAssertFalse(monitor.chargingPaused, "The pre-sleep pause leaves the state alone, as between the bounds")
        monitor.resumeAfterWake()
        awaitCondition { hw.writes.count >= 7 }
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.suffix(2)), ["allow", "hold-sleep"],
                       "Wake resumes the charge and tries the hold again")
        XCTAssertEqual(monitor.recoveryWarning, BatteryMonitor.sleepHoldFailedWarning)
        // Nothing left to hold: unplugging clears the intent on a tick with
        // no helper call, and the warning with it.
        let before = hw.writes.count
        hw.connected = false
        monitor.refresh()
        drainCallbacks()
        XCTAssertNil(monitor.recoveryWarning)
        XCTAssertEqual(hw.writes.count, before, "A hold never applied has nothing to release")
        // Plugged in again with pmset answering: the hold engages and no
        // warning returns.
        hw.connected = true
        hw.stopFailing("hold-sleep")
        monitor.refresh()
        awaitCondition { monitor.sleepHoldActive }
        drainCallbacks()
        XCTAssertNil(monitor.recoveryWarning)
    }

    /// A discharge start the helper refuses part-way can leave CHIE or the
    /// sleep override in force, and activeDischarging stays false, so no
    /// stop path would release them. The app puts them back at once, and a
    /// rollback that fails too joins the cleanup retry.
    func testAFailedDischargeStartPutsItsOverridesBackAndRetriesWhenThatFails() {
        let hw = Hardware()
        hw.percentage = 70
        hw.preferences.values["autoDischargeEnabled"] = true
        let discharge = "discharge:\(pid)"
        hw.fail(discharge)
        let monitor = hw.monitor(startMonitoring: true)
        awaitCondition { hw.writes.count >= 7 }
        drainCallbacks()
        XCTAssertEqual(hw.writes, ["nodischarge", "inhibit", "spawn-watchdog:\(pid)",
                                   "nodischarge", discharge, "nodischarge", "spawn-watchdog:\(pid)"],
                       "The failed start is rolled back before the watchdog is respawned")
        XCTAssertFalse(monitor.activeDischarging)
        XCTAssertNil(monitor.recoveryWarning)
        // The rollback fails as well: the cleanup retry takes over.
        let gate = hw.blockNext(discharge)
        monitor.refresh()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        hw.fail("nodischarge")
        gate.release.signal()
        awaitCondition { hw.writes.count >= 11 }
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.suffix(4)), ["nodischarge", discharge, "nodischarge", "spawn-watchdog:\(pid)"])
        XCTAssertEqual(monitor.recoveryWarning, BatteryMonitor.cleanupWarning)
        // The helper answers again: the retry restores, respawns the
        // watchdog, and the discharge starts on the refresh that follows.
        hw.stopFailing("nodischarge")
        hw.stopFailing(discharge)
        hw.clock = hw.clock.addingTimeInterval(130)
        monitor.refresh()
        awaitCondition { monitor.activeDischarging }
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.suffix(4)), ["nodischarge", "spawn-watchdog:\(pid)", "nodischarge", discharge])
        XCTAssertNil(monitor.recoveryWarning)
    }

    /// A leftover CHIE from a start whose rollback keeps failing drains the
    /// battery below the lower bound, where the charge arms a sleep hold as
    /// usual. The hold must not stand in the cleanup's way, or the cleanup
    /// would wait for as long as the leftover kept the battery low: the
    /// retry runs with the hold engaged, its restore releases the hold, and
    /// the refresh that follows arms it again.
    func testAPendingCleanupRunsDespiteANewSleepHoldAndReArmsIt() {
        let hw = Hardware()
        hw.percentage = 80
        hw.preferences.values["autoDischargeEnabled"] = true
        hw.dischargeFailsAfterApplying = true
        let discharge = "discharge:\(pid)"
        let gate = hw.blockNext(discharge)
        let monitor = hw.monitor(startMonitoring: true)
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        hw.fail("nodischarge")
        gate.release.signal()
        awaitCondition { monitor.recoveryWarning == BatteryMonitor.cleanupWarning }
        XCTAssertTrue(hw.dischargeApplied, "The helper applied CHIE, failed, and its rollback failed too")
        XCTAssertFalse(monitor.activeDischarging)
        // Auto Discharge is turned off, and the leftover CHIE drains the
        // battery below the lower bound while the helper keeps refusing:
        // the due retry fails, and the charge then arms its hold as usual.
        monitor.autoDischargeEnabled = false
        hw.percentage = 30
        hw.clock = hw.clock.addingTimeInterval(130)
        monitor.refresh()
        awaitCondition { hw.writes.filter { $0 == "nodischarge" }.count == 4 }
        drainCallbacks()
        XCTAssertEqual(monitor.recoveryWarning, BatteryMonitor.cleanupWarning)
        monitor.refresh()
        awaitCondition { monitor.sleepHoldActive }
        drainCallbacks()
        XCTAssertTrue(monitor.chargeToUpperBound)
        XCTAssertEqual(Array(hw.writes.suffix(2)), ["allow", "hold-sleep"],
                       "A pending cleanup does not keep the Mac from being held awake")
        // The helper answers again: the retry runs with the hold engaged,
        // its restore releases the hold, and the refresh that follows arms
        // it again.
        hw.stopFailing("nodischarge")
        hw.clock = hw.clock.addingTimeInterval(130)
        monitor.refresh()
        awaitCondition { !hw.dischargeApplied && hw.writes.last == "hold-sleep" }
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.suffix(3)), ["nodischarge", "spawn-watchdog:\(pid)", "hold-sleep"])
        XCTAssertTrue(monitor.sleepHoldActive)
        XCTAssertNil(monitor.recoveryWarning)
        XCTAssertEqual(hw.writes.filter { $0 == discharge }.count, 1, "Discharge was off: no new start")
    }

    /// The hold can already be engaged when a discharge start fails: the
    /// battery reads above the upper bound at a poll before the state
    /// machine released the hold, the start's first nodischarge releases it
    /// at the helper, and the app's flag goes stale. The release the state
    /// machine then wants waits for the cleanup (CHIE may still be set),
    /// and once the leftover CHIE has drained the battery below the lower
    /// bound the flag matches the intent again, so nothing else would ever
    /// correct it. The cleanup retry must not wait for it: the restore
    /// lands, the flag is forgotten, and the hold re-arms.
    func testAPendingCleanupIsNotBlockedByAStaleSleepHoldFlag() {
        let hw = Hardware()
        hw.percentage = 30
        hw.preferences.values["autoDischargeEnabled"] = true
        hw.dischargeFailsAfterApplying = true
        let monitor = hw.monitor(startMonitoring: true)
        awaitCondition { monitor.sleepHoldActive }
        drainCallbacks()
        XCTAssertEqual(hw.writes, ["nodischarge", "allow", "spawn-watchdog:\(pid)", "hold-sleep"])
        hw.percentage = 80
        let discharge = "discharge:\(pid)"
        let gate = hw.blockNext(discharge)
        monitor.refresh()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        hw.fail("nodischarge")
        hw.fail("release-sleep-hold")
        gate.release.signal()
        awaitCondition { monitor.recoveryWarning == BatteryMonitor.cleanupWarning }
        XCTAssertTrue(hw.dischargeApplied)
        XCTAssertTrue(monitor.sleepHoldActive, "Stale: the start's own nodischarge released the hold")
        // Auto Discharge is turned off (a start is otherwise tried again at
        // every poll above the bound). At the bound the state machine
        // inhibits; the release it would issue waits for the cleanup, since
        // CHIE may still be set and sleep must not come back before it is
        // cleared.
        monitor.autoDischargeEnabled = false
        monitor.refresh()
        awaitCondition { monitor.chargingPaused }
        drainCallbacks()
        XCTAssertFalse(hw.writes.contains("release-sleep-hold"), "No release while CHIE may still be set")
        XCTAssertTrue(monitor.sleepHoldActive)
        // The leftover CHIE drains the battery below the lower bound: the
        // charge wants a hold, which the stale flag says is in force, so
        // no hold op is issued any more.
        hw.percentage = 30
        monitor.refresh()
        awaitCondition { !monitor.chargingPaused }
        drainCallbacks()
        XCTAssertTrue(monitor.chargeToUpperBound)
        XCTAssertTrue(monitor.sleepHoldActive)
        // The helper answers again: the due retry restores regardless of
        // the flag, forgets the hold, and the refresh that follows arms it.
        hw.stopFailing("nodischarge")
        hw.stopFailing("release-sleep-hold")
        hw.clock = hw.clock.addingTimeInterval(130)
        monitor.refresh()
        awaitCondition { !hw.dischargeApplied && hw.writes.last == "hold-sleep" }
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.suffix(3)), ["nodischarge", "spawn-watchdog:\(pid)", "hold-sleep"])
        XCTAssertTrue(monitor.sleepHoldActive)
        XCTAssertNil(monitor.recoveryWarning)
        XCTAssertEqual(hw.writes.filter { $0 == discharge }.count, 1, "Discharge was off: no new start")
    }

    /// With a hold armed during a pending cleanup, turning Auto Charge off
    /// ends the hold's intent. The release must wait for the cleanup: the
    /// leftover it has to put back may include CHIE, and sleep re-enabled
    /// with CHIE set is the clamshell blackout the helper's own restore
    /// refuses. The cleanup's nodischarge clears CHIE first and restores
    /// sleep second, and its completion forgets the hold.
    func testAHoldReleaseWaitsForThePendingCleanupWhileCHIEMayBeSet() {
        let hw = Hardware()
        hw.percentage = 80
        hw.preferences.values["autoDischargeEnabled"] = true
        hw.dischargeFailsAfterApplying = true
        let discharge = "discharge:\(pid)"
        let gate = hw.blockNext(discharge)
        let monitor = hw.monitor(startMonitoring: true)
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        hw.fail("nodischarge")
        gate.release.signal()
        awaitCondition { monitor.recoveryWarning == BatteryMonitor.cleanupWarning }
        XCTAssertTrue(hw.dischargeApplied)
        XCTAssertTrue(hw.sleepOverridden)
        // Auto Discharge off; the leftover CHIE drains the battery below the
        // lower bound, and the charge arms its hold.
        monitor.autoDischargeEnabled = false
        hw.percentage = 30
        monitor.refresh()
        awaitCondition { monitor.sleepHoldActive }
        drainCallbacks()
        // Auto Charge off: the hold is no longer wanted, but CHIE is still
        // set, so no release goes out and sleep stays disabled.
        monitor.autoManageEnabled = false
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertFalse(hw.writes.contains("release-sleep-hold"), "Sleep must not come back while CHIE may be set")
        XCTAssertTrue(hw.sleepOverridden)
        XCTAssertTrue(monitor.sleepHoldActive)
        XCTAssertEqual(monitor.recoveryWarning, BatteryMonitor.cleanupWarning)
        // The helper answers again: the due retry clears CHIE, then restores
        // sleep, and the hold is forgotten with nothing left to re-arm.
        hw.stopFailing("nodischarge")
        hw.clock = hw.clock.addingTimeInterval(130)
        monitor.refresh()
        awaitCondition { !monitor.sleepHoldActive && monitor.recoveryWarning == nil }
        drainCallbacks()
        XCTAssertFalse(hw.dischargeApplied)
        XCTAssertFalse(hw.sleepOverridden)
        XCTAssertFalse(hw.writes.contains("release-sleep-hold"))
        XCTAssertEqual(Array(hw.writes.suffix(2)), ["nodischarge", "spawn-watchdog:\(pid)"])
    }

    /// A running monitor polls at each power-source change instead of
    /// waiting out its timer, through the subscription its IO hands it; a
    /// monitor that was never started subscribes to nothing, and one that
    /// goes away ends its subscription. The tests reach that subscription
    /// through the harness only: a monitor under test that listened to the
    /// real Mac was polled whenever the Mac's own battery ticked, which
    /// retried a refused discharge start in the middle of
    /// testAPendingCleanupRunsDespiteANewSleepHoldAndReArmsIt (2026-11-12).
    func testAPowerSourceChangePollsAtOnceThroughTheIOSubscription() {
        let idle = Hardware()
        let unstarted = idle.monitor()
        XCTAssertFalse(idle.observingPowerSource)
        XCTAssertNil(unstarted.state)

        let hw = Hardware()
        var monitor: BatteryMonitor? = hw.monitor(startMonitoring: true)
        drainCallbacks()
        XCTAssertTrue(hw.observingPowerSource)
        XCTAssertEqual(monitor?.state?.percentage, 50)
        hw.percentage = 51
        hw.powerSourceChanged()
        XCTAssertEqual(monitor?.state?.percentage, 51, "Polled by the change itself, not by the timer")
        drainCallbacks()
        monitor = nil
        XCTAssertFalse(hw.observingPowerSource, "The subscription ends with the monitor")
    }

    func testStandsByForAnEarlierInstanceAndTakesOverWhenItQuits() {
        let hw = Hardware()
        hw.competing = "Ampere running as alice"
        let monitor = hw.monitor(startMonitoring: true)
        XCTAssertEqual(monitor.chargeControlHold, .otherInstance("Ampere running as alice"))
        XCTAssertTrue(monitor.standingBy)
        XCTAssertEqual(hw.installs, 0)
        XCTAssertFalse(monitor.accountAuthorized)
        monitor.refresh()
        monitor.prepareForSleep()
        monitor.resumeAfterWake()
        monitor.toggleCharging()
        drainCallbacks()
        XCTAssertEqual(hw.writes, [], "standing by never writes")
        XCTAssertNil(monitor.lastError)

        hw.competing = nil
        monitor.refresh()
        drainCallbacks()
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertTrue(monitor.accountAuthorized)
        let pid = ProcessInfo.processInfo.processIdentifier
        XCTAssertEqual(Array(hw.writes.prefix(3)), ["nodischarge", "inhibit", "spawn-watchdog:\(pid)"],
                       "takeover runs the same reconciliation as a launch")
        XCTAssertTrue(monitor.chargingPaused)
    }

    func testTakeoverByAnUnauthorizedAccountPromptsOnceAndThenManages() {
        let hw = Hardware()
        hw.competing = "Ampere running as alice"
        hw.authorized = false
        let monitor = hw.monitor(startMonitoring: true)
        XCTAssertEqual(hw.installs, 0, "standing by never prompts")
        hw.competing = nil
        monitor.refresh()
        drainCallbacks()
        XCTAssertEqual(hw.installs, 1)
        XCTAssertTrue(monitor.accountAuthorized)
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertEqual(Array(hw.writes.prefix(2)), ["nodischarge", "inhibit"])
    }

    func testDeclinedTakeoverPromptHoldsChargeControlUntilTheNextGrant() {
        let hw = Hardware()
        hw.competing = "Ampere running as alice"
        hw.authorized = false
        hw.installSucceeds = false
        let monitor = hw.monitor(startMonitoring: true)
        hw.competing = nil
        monitor.refresh()
        monitor.refresh()
        monitor.prepareForSleep()
        monitor.resumeAfterWake()
        drainCallbacks()
        XCTAssertEqual(hw.installs, 1, "one prompt per takeover, not one per poll")
        XCTAssertEqual(monitor.chargeControlHold, .accessDeclined)
        XCTAssertFalse(monitor.standingBy, "the controls stay available so a click can grant access")
        XCTAssertFalse(monitor.accountAuthorized)
        XCTAssertEqual(hw.writes, [])

        hw.installSucceeds = true
        monitor.toggleCharging()
        awaitCondition { monitor.chargingPaused }
        XCTAssertEqual(hw.installs, 2)
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertTrue(monitor.accountAuthorized)
        XCTAssertEqual(hw.writes.first, "inhibit")
    }

    func testStandingByBlocksRevokeAndTheRestoreAtQuit() {
        let hw = Hardware()
        hw.competing = "Ampere running as alice"
        let monitor = hw.monitor(startMonitoring: true)
        monitor.removeSudoRule()
        drainCallbacks()
        XCTAssertEqual(monitor.lastError, "Charge control is in use by Ampere running as alice; revoke from that account")
        monitor.restoreBeforeTermination()
        XCTAssertEqual(hw.writes, [])
    }

    /// A started copy looks for a newer release five minutes after launch.
    /// What the check does, and when the ones after it come, is held in
    /// UpdateScheduleTests.
    func testLaunchSetsTheFirstUpdateCheckFiveMinutesOut() {
        let hw = Hardware()
        let monitor = hw.monitor(startMonitoring: true)
        XCTAssertEqual(monitor.updateCheckDue, hw.clock.addingTimeInterval(300))
        XCTAssertNil(hw.monitor().updateCheckDue, "a monitor that is never started looks for none")
    }

    func testLaunchRegistersTheCleanupJobForAnInstalledCopy() {
        let hw = Hardware()
        hw.bundlePath = "/Applications/Ampere.app"
        let monitor = hw.monitor(startMonitoring: true)
        let pid = ProcessInfo.processInfo.processIdentifier
        XCTAssertEqual(Array(hw.writes.prefix(4)), ["nodischarge", "inhibit", "spawn-watchdog:\(pid)",
                                                     "register-daemon:/Applications/Ampere.app"],
                       "registered over the passwordless rule, after the launch cleanup")
        XCTAssertTrue(hw.daemonRegistered)
        XCTAssertTrue(monitor.accountAuthorized)
    }

    func testLaunchLeavesARegisteredCleanupJobAlone() {
        let hw = Hardware()
        hw.bundlePath = "/Applications/Ampere.app"
        hw.daemonRegistered = true
        _ = hw.monitor(startMonitoring: true)
        XCTAssertFalse(hw.writes.contains { $0.hasPrefix("register-daemon:") })
    }

    func testADebugBuildOrTranslocatedCopyRegistersNoCleanupJob() {
        let hw = Hardware()
        XCTAssertNil(hw.bundlePath)
        _ = hw.monitor(startMonitoring: true)
        XCTAssertFalse(hw.writes.contains { $0.hasPrefix("register-daemon:") })
    }

    func testGrantingAccessAgainRegistersTheCleanupJob() {
        let hw = Hardware()
        hw.bundlePath = "/Applications/Ampere.app"
        hw.competing = "Ampere running as alice"
        hw.authorized = false
        hw.installSucceeds = false
        let monitor = hw.monitor(startMonitoring: true)
        hw.competing = nil
        monitor.refresh()
        drainCallbacks()
        XCTAssertEqual(monitor.chargeControlHold, .accessDeclined)
        XCTAssertFalse(hw.daemonRegistered, "a declined prompt registers nothing")

        hw.installSucceeds = true
        monitor.toggleCharging()
        awaitCondition { monitor.chargingPaused }
        XCTAssertTrue(hw.daemonRegistered)
        XCTAssertEqual(hw.writes, ["register-daemon:/Applications/Ampere.app", "inhibit"])
    }

    func testLaunchWithFullBatteryBelowLowerBoundDoesNotAllowCharging() {
        let hw = Hardware()
        hw.percentage = 94
        hw.full = true
        hw.preferences.values["chargeLowerBound"] = 95
        hw.preferences.values["chargeUpperBound"] = 100
        hw.preferences.values["chargeToUpperBound"] = true
        let monitor = hw.monitor(startMonitoring: true, locked: false)
        XCTAssertTrue(monitor.chargingPaused)
        XCTAssertFalse(monitor.chargeToUpperBound)
        XCTAssertFalse(hw.writes.contains("allow"))
    }

    func testExistingHelperForAnotherAccountTriggersSetup() {
        let hw = Hardware()
        hw.authorized = false
        let monitor = hw.monitor(startMonitoring: true)
        XCTAssertEqual(hw.installs, 1)
        XCTAssertTrue(monitor.chargingPaused)
    }

    func testExistingAuthorizedHelperDoesNotTriggerSetup() {
        let hw = Hardware()
        let monitor = hw.monitor(startMonitoring: true)
        XCTAssertEqual(hw.installs, 0)
        XCTAssertTrue(monitor.chargingPaused)
    }

    // MARK: - Native charge limit (firmware without CHTE)

    private var pid: Int32 { ProcessInfo.processInfo.processIdentifier }

    /// A monitor that took charge control on CHTE-less firmware: launch
    /// cleanup skips the inhibit write and the first poll hands the macOS
    /// charge limit its target.
    private func nativeMonitor(_ hw: Hardware) -> BatteryMonitor {
        hw.chteMissing = true
        let monitor = hw.monitor(startMonitoring: true)
        XCTAssertTrue(monitor.nativeLimitMode)
        awaitCondition { hw.writes.count >= 4 }
        return monitor
    }

    func testNativeMode_LaunchBetweenBoundsHoldsAtTheCurrentLevel() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = nativeMonitor(hw)
        XCTAssertEqual(hw.writes, ["nodischarge", "native-limit-release", "spawn-watchdog:\(pid)", "native-limit:50"],
                       "Launch cleanup releases whatever a crashed session left, then the first poll sets the target")
        XCTAssertTrue(monitor.chargingPaused)
        // The firmware may let the level tick up before the target applies:
        // the hold follows it up, once per new level, so nothing is drained
        // back to 50.
        hw.percentage = 51
        monitor.refresh()
        awaitCondition { hw.writes.last == "native-limit:51" }
        for _ in 0..<3 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes.count, 5, "The same level is not written twice")
        // A dip under load on AC is not followed: the firmware leaves a shallow
        // dip alone and charges a deeper one back, and the hold never tops it up.
        hw.percentage = 50
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes.count, 5)
        XCTAssertFalse(hw.writes.contains("inhibit"))
        XCTAssertFalse(hw.writes.contains("allow"))
    }

    func testNativeMode_BelowLowerChargesToUpperThenHoldsThere() {
        let hw = Hardware()
        hw.percentage = 30
        let monitor = nativeMonitor(hw)
        XCTAssertEqual(hw.writes.last, "native-limit:60")
        XCTAssertTrue(monitor.chargeToUpperBound)
        XCTAssertFalse(monitor.chargingPaused)
        hw.percentage = 60
        monitor.refresh()
        drainCallbacks()
        XCTAssertTrue(monitor.chargingPaused)
        XCTAssertFalse(monitor.chargeToUpperBound)
        XCTAssertEqual(hw.writes.filter { $0.hasPrefix("native-limit:") }, ["native-limit:60"],
                       "Reaching the bound turns the target into a hold without another write")
    }

    func testNativeMode_UnplugTracksTheLevelDownSoAReconnectDoesNotCharge() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = nativeMonitor(hw)
        hw.connected = false
        hw.percentage = 45
        monitor.refresh()
        awaitCondition { hw.writes.last == "native-limit:45" }
        hw.percentage = 44
        monitor.refresh()
        awaitCondition { hw.writes.last == "native-limit:44" }
        hw.connected = true
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes.last, "native-limit:44", "Reconnecting between the bounds parks at the current level")
        XCTAssertTrue(monitor.chargingPaused)
    }

    func testNativeMode_DischargeToUpperIsTheFirmwareDrain() {
        let hw = Hardware()
        hw.percentage = 80
        hw.preferences.values["autoDischargeEnabled"] = true
        let monitor = nativeMonitor(hw)
        XCTAssertEqual(hw.writes.last, "native-limit:60")
        XCTAssertTrue(monitor.activeDischarging)
        XCTAssertFalse(hw.writes.contains { $0.hasPrefix("discharge:") }, "CHIE is never written in native mode")
        hw.percentage = 60
        monitor.refresh()
        drainCallbacks()
        XCTAssertFalse(monitor.activeDischarging)
        XCTAssertEqual(hw.writes.filter { $0.hasPrefix("native-limit:") }, ["native-limit:60"])
    }

    /// macOS's own calibration charge: powerd sets its charge-to-full
    /// override, charges the battery to 100%, and ignores the limit
    /// meanwhile, while still registering every target it is handed. The
    /// panel must not call that a hold (the status line and the ETA read
    /// the published flag and chargingTarget), the health check must not
    /// pass on a limit nobody enforces, and the hold must keep following
    /// the level up so that when the override clears the limit is where
    /// the battery is and the hold resumes there, as after Charge to Full.
    /// Full does not end the override (powerd lifts it by the clock, about
    /// 12 hours after it began): the panel then says the charge is done
    /// and the wait is on (nativeCalibrationChargeDone), still suspended.
    func testNativeMode_MacOSCalibrationChargeOverridesTheHold() {
        let hw = Hardware()
        hw.percentage = 47
        let monitor = nativeMonitor(hw)
        XCTAssertEqual(hw.writes.last, "native-limit:47")
        XCTAssertTrue(monitor.chargingPaused)
        for _ in 0..<5 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(monitor.lastHealthCheckStatus, "pass")
        XCTAssertEqual(monitor.lastHealthCheckSMC, "macOS limit=47%\nCHIE=0x00")
        XCTAssertFalse(monitor.nativeChargeToFullOverride)
        XCTAssertFalse(monitor.chargeLimitOverridden)
        XCTAssertFalse(monitor.nativeCalibrationChargeDone)
        XCTAssertEqual(monitor.chargingTarget, 60)

        // The override begins and the level starts climbing.
        hw.chargeToFullOverride = true
        hw.percentage = 48
        monitor.refresh()
        XCTAssertTrue(monitor.nativeChargeToFullOverride, "Read on the poll that saw it")
        XCTAssertTrue(monitor.chargeLimitOverridden)
        XCTAssertEqual(monitor.chargingTarget, 100, "The ETA aims at full")
        XCTAssertFalse(monitor.nativeCalibrationChargeDone, "Not full yet")
        awaitCondition { hw.writes.last == "native-limit:48" }
        drainCallbacks()
        monitor.refresh()
        drainCallbacks()
        XCTAssertEqual(monitor.lastHealthCheckStatus, "suspended")
        XCTAssertEqual(monitor.lastHealthCheckSMC, "macOS limit=48% (ignored by macOS)\nCHIE=0x00")
        XCTAssertEqual(monitor.lastHealthCheckExpected, "")
        XCTAssertNil(monitor.healthWarning)
        XCTAssertTrue(monitor.chargingPaused, "The state machine's hold stands; only macOS ignores it")
        XCTAssertFalse(monitor.chargeToUpperBound)

        // Full. The hold has followed the level there.
        hw.percentage = 100
        monitor.refresh()
        awaitCondition { hw.writes.last == "native-limit:100" }
        drainCallbacks()
        monitor.refresh()
        drainCallbacks()
        XCTAssertEqual(monitor.lastHealthCheckSMC, "macOS limit=100% (ignored by macOS)\nCHIE=0x00")
        XCTAssertEqual(monitor.lastHealthCheckStatus, "suspended", "Full battery or not, nobody enforces the limit")
        XCTAssertTrue(monitor.nativeChargeToFullOverride, "Full does not end the override; powerd lifts it by the clock")
        XCTAssertTrue(monitor.chargeLimitOverridden)
        XCTAssertTrue(monitor.nativeCalibrationChargeDone, "The charge is done and the wait is on")

        // The override clears: the limit applies again, at the level the
        // battery is at, and the hold resumes there with discharge off.
        hw.chargeToFullOverride = false
        monitor.refresh()
        drainCallbacks()
        XCTAssertFalse(monitor.nativeChargeToFullOverride)
        XCTAssertFalse(monitor.chargeLimitOverridden)
        XCTAssertFalse(monitor.nativeCalibrationChargeDone)
        XCTAssertEqual(monitor.chargingTarget, 60)
        XCTAssertEqual(monitor.lastHealthCheckStatus, "pass")
        XCTAssertEqual(monitor.lastHealthCheckSMC, "macOS limit=100%\nCHIE=0x00")
        XCTAssertTrue(monitor.chargingPaused)
        XCTAssertFalse(monitor.activeDischarging)
        XCTAssertEqual(hw.writes.filter { $0.hasPrefix("native-limit:") },
                       ["native-limit:47", "native-limit:48", "native-limit:100"])
    }

    /// A Charge to Full is not overridden by the calibration charge: both
    /// go to 100, so the panel keeps describing the user's own request.
    func testNativeMode_CalibrationChargeDoesNotOverrideAChargeToFull() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = nativeMonitor(hw)
        monitor.setChargeToFull(true)
        awaitCondition { hw.writes.last == "native-limit:100" }
        drainCallbacks()
        hw.chargeToFullOverride = true
        monitor.refresh()
        drainCallbacks()
        XCTAssertTrue(monitor.nativeChargeToFullOverride)
        XCTAssertFalse(monitor.chargeLimitOverridden)
        XCTAssertEqual(monitor.chargingTarget, 100)
    }

    /// A worn battery's BMS can end the calibration charge below a
    /// displayed 100%: the gauge's fully-charged flag, not the percentage,
    /// says the charge is done, as for every other bound at 100.
    func testNativeMode_CalibrationChargeDoneWhenFullyChargedBelow100() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = nativeMonitor(hw)
        hw.chargeToFullOverride = true
        hw.percentage = 99
        monitor.refresh()
        awaitCondition { hw.writes.last == "native-limit:99" }
        drainCallbacks()
        XCTAssertTrue(monitor.chargeLimitOverridden)
        XCTAssertFalse(monitor.nativeCalibrationChargeDone)
        hw.full = true
        monitor.refresh()
        drainCallbacks()
        XCTAssertTrue(monitor.nativeCalibrationChargeDone)
        XCTAssertTrue(monitor.chargeLimitOverridden, "Done is not over: the override stands until powerd's next check")
    }

    func testNativeMode_AboveUpperWithoutDischargeHoldsWhereItIs() {
        let hw = Hardware()
        hw.percentage = 80
        let monitor = nativeMonitor(hw)
        XCTAssertEqual(hw.writes.last, "native-limit:80")
        XCTAssertFalse(monitor.activeDischarging)
    }

    func testNativeMode_ManualPauseHoldsAndResumeReleases() {
        let hw = Hardware()
        hw.preferences.values["autoManageEnabled"] = false
        hw.percentage = 50
        hw.chteMissing = true
        let monitor = hw.monitor(startMonitoring: true)
        drainCallbacks()
        XCTAssertEqual(hw.writes, ["nodischarge", "native-limit-release", "spawn-watchdog:\(pid)"],
                       "Manual mode leaves the macOS setting alone once launch cleanup has released any leftover")
        monitor.toggleCharging()
        awaitCondition { hw.writes.last == "native-limit:50" }
        XCTAssertTrue(monitor.chargingPaused)
        monitor.toggleCharging()
        awaitCondition { hw.writes.last == "native-limit-release" }
        XCTAssertFalse(monitor.chargingPaused)
    }

    func testNativeMode_HealthCheckPassesThenRepairsADriftedLimit() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = nativeMonitor(hw)
        for _ in 0..<5 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(monitor.lastHealthCheckStatus, "pass")
        XCTAssertEqual(monitor.lastHealthCheckSMC, "macOS limit=50%\nCHIE=0x00")
        // Someone else cleared the limit. Inside the settle window nothing is
        // reported; past it the check fails silently and re-issues the target.
        hw.clearRegisteredLimits()
        monitor.refresh()
        drainCallbacks()
        XCTAssertEqual(monitor.lastHealthCheckStatus, "pass", "Still settling: no verdict yet")
        hw.clock = hw.clock.addingTimeInterval(200)
        monitor.refresh()
        drainCallbacks()
        XCTAssertEqual(monitor.lastHealthCheckStatus, "FAIL")
        XCTAssertNil(monitor.healthWarning, "The first repair is silent")
        monitor.refresh()
        awaitCondition { hw.writes.filter { $0 == "native-limit:50" }.count == 2 }
        hw.clock = hw.clock.addingTimeInterval(200)
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(monitor.lastHealthCheckStatus, "pass")
        XCTAssertNil(monitor.healthWarning)
    }

    func testNativeMode_ALimitThatNeverSticksWarnsAfterOneSilentRepair() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = nativeMonitor(hw)
        for _ in 0..<5 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(monitor.lastHealthCheckStatus, "pass")
        // powerd drops the limit and applies none of the re-issued targets.
        hw.enforcesLimits = false
        hw.clearRegisteredLimits()
        hw.clock = hw.clock.addingTimeInterval(200)
        monitor.refresh()
        drainCallbacks()
        XCTAssertEqual(monitor.lastHealthCheckStatus, "FAIL")
        XCTAssertNil(monitor.healthWarning, "The first repair is silent")
        monitor.refresh()
        awaitCondition { hw.writes.filter { $0 == "native-limit:50" }.count == 2 }
        hw.clock = hw.clock.addingTimeInterval(200)
        monitor.refresh()
        drainCallbacks()
        XCTAssertEqual(monitor.lastHealthCheckStatus, "FAIL")
        XCTAssertNotNil(monitor.healthWarning,
                        "A mismatch that survives a repair shows the warning; the repair write landing proves nothing")
        // Enforcement returns: the next repair sticks and the warning clears.
        hw.enforcesLimits = true
        monitor.refresh()
        awaitCondition { hw.writes.filter { $0 == "native-limit:50" }.count == 3 }
        hw.clock = hw.clock.addingTimeInterval(200)
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(monitor.lastHealthCheckStatus, "pass")
        XCTAssertNil(monitor.healthWarning)
    }

    /// The same cancel through the macOS charge limit: a full charge started
    /// on top of a charge to the upper bound settles on a hold at the
    /// current level, not on the upper bound.
    func testNativeMode_CancelFullChargeClearsAnEarlierChargeToUpper() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = nativeMonitor(hw)
        monitor.chargeToUpperBound = true
        monitor.refresh()
        awaitCondition { hw.writes.last == "native-limit:60" }
        monitor.setChargeToFull(true)
        awaitCondition { hw.writes.last == "native-limit:100" }
        monitor.setChargeToFull(false)
        awaitCondition { hw.writes.last == "native-limit:50" }
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.suffix(3)), ["native-limit:60", "native-limit:100", "native-limit:50"])
        XCTAssertTrue(monitor.chargingPaused)
        XCTAssertFalse(monitor.chargeToUpperBound)
        XCTAssertFalse(monitor.chargeToFull)
    }

    func testNativeMode_CancelledFullChargeIsHeldWhenItsWriteCompletes() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = nativeMonitor(hw)
        let gate = hw.blockNext("native-limit:100")
        monitor.setChargeToFull(true)
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        monitor.setChargeToFull(false)
        gate.release.signal()
        awaitCondition { hw.writes.last == "native-limit:50" }
        XCTAssertEqual(Array(hw.writes.suffix(2)), ["native-limit:100", "native-limit:50"],
                       "The hold lands from the write's own completion, not at the next poll")
        XCTAssertTrue(monitor.chargingPaused)
        XCTAssertFalse(monitor.chargeToFull)
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes.filter { $0 == "native-limit:50" }.count, 2, "Later polls find the hold current")
    }

    func testNativeMode_FullChargeCancelledDuringItsWriteIsSettledBeforeSleep() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = nativeMonitor(hw)
        let gate = hw.blockNext("native-limit:100")
        monitor.setChargeToFull(true)
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        monitor.setChargeToFull(false)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) { gate.release.signal() }
        monitor.prepareForSleep()
        XCTAssertEqual(Array(hw.writes.suffix(2)), ["native-limit:100", "native-limit:50"],
                       "The hold lands before sleep; refresh is blocked until wake")
        drainCallbacks() // the taken-over write's queued completion runs and changes nothing
        monitor.refresh()
        XCTAssertEqual(hw.writes.last, "native-limit:50")
        monitor.resumeAfterWake()
        drainCallbacks()
        XCTAssertEqual(hw.writes.filter { $0 == "native-limit:50" }.count, 2, "Wake finds the target current")
        XCTAssertTrue(monitor.chargingPaused)
        XCTAssertFalse(monitor.chargeToFull)
    }

    /// The helper call in flight when sleep begins need not be a target
    /// write. A cleanup retry holds the same in-flight token, and only its
    /// main-queue completion gives it back, which cannot run while the
    /// sleep handler occupies the main queue: a full charge cancelled
    /// during the retry was left at 100% through sleep, the settling poll
    /// refusing to write. Once the helper has returned, the target is
    /// settled whatever completion is still queued.
    func testNativeMode_FullChargeCancelledDuringACleanupRetryIsSettledBeforeSleep() {
        let hw = Hardware()
        hw.percentage = 50
        hw.fail("nodischarge")
        let monitor = nativeMonitor(hw)
        drainCallbacks()
        XCTAssertEqual(monitor.recoveryWarning, BatteryMonitor.cleanupWarning)
        monitor.setChargeToFull(true)
        awaitCondition { hw.writes.last == "native-limit:100" }
        drainCallbacks()
        // The retry comes due and is still in the helper when the full
        // charge is cancelled and the lid closes.
        hw.stopFailing("nodischarge")
        let gate = hw.blockNext("nodischarge")
        hw.clock = hw.clock.addingTimeInterval(130)
        monitor.refresh()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        monitor.setChargeToFull(false)
        XCTAssertFalse(monitor.chargeToFull)
        XCTAssertEqual(hw.registered, [100], "The retry is in flight: the cancel has written nothing yet")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) { gate.release.signal() }
        monitor.prepareForSleep()
        XCTAssertEqual(Array(hw.writes.suffix(3)), ["nodischarge", "spawn-watchdog:\(pid)", "native-limit:50"],
                       "The hold lands before sleep, behind the retry it waited for")
        XCTAssertEqual(hw.registered, [50], "A cancelled full charge does not ride through sleep at 100%")
        drainCallbacks() // the retry's queued completion runs and changes nothing
        XCTAssertEqual(hw.registered, [50])
        monitor.resumeAfterWake()
        drainCallbacks()
        XCTAssertEqual(hw.writes.filter { $0 == "native-limit:50" }.count, 2, "Wake finds the target current")
        XCTAssertTrue(monitor.chargingPaused)
        XCTAssertFalse(monitor.chargeToFull)
        XCTAssertNil(monitor.recoveryWarning, "The retry itself landed")
    }

    /// The same sleep with the retry failing again, and with wake arriving
    /// before the retry's completion has run: the target is settled before
    /// sleep either way, the completion that runs after wake neither
    /// writes it a second time nor disturbs the poll, and the cleanup stays
    /// pending for its next interval.
    func testNativeMode_ACleanupRetryThatFailsAgainStillLetsSleepSettleTheTarget() {
        let hw = Hardware()
        hw.percentage = 50
        hw.fail("nodischarge")
        let monitor = nativeMonitor(hw)
        drainCallbacks()
        monitor.setChargeToFull(true)
        awaitCondition { hw.writes.last == "native-limit:100" }
        drainCallbacks()
        let gate = hw.blockNext("nodischarge")
        hw.clock = hw.clock.addingTimeInterval(130)
        monitor.refresh()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        monitor.setChargeToFull(false)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) { gate.release.signal() }
        monitor.prepareForSleep()
        XCTAssertEqual(Array(hw.writes.suffix(2)), ["nodischarge", "native-limit:50"])
        XCTAssertEqual(hw.registered, [50])
        monitor.resumeAfterWake() // before the retry's completion has run
        drainCallbacks()
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes.filter { $0 == "native-limit:50" }.count, 2, "Written once at launch and once before sleep")
        XCTAssertEqual(hw.registered, [50])
        XCTAssertTrue(monitor.chargingPaused)
        XCTAssertEqual(monitor.recoveryWarning, BatteryMonitor.cleanupWarning, "Still pending: the retry failed")
    }

    func testNativeMode_SleepHooksWriteNothingAndQuitRestores() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = nativeMonitor(hw)
        let before = hw.writes.count
        monitor.prepareForSleep()
        monitor.resumeAfterWake()
        drainCallbacks()
        XCTAssertEqual(hw.writes.count, before, "No pre-sleep pause and no wake re-assert: the firmware holds the target")
        monitor.restoreBeforeTermination()
        XCTAssertEqual(hw.writes.last, "restore")
    }

    // MARK: - No mechanism (firmware without CHTE under a macOS without the charge limit)

    func testNoMechanism_MonitorsOnlyWithoutInstallingOrWritingAnything() {
        let hw = Hardware()
        hw.chteMissing = true
        hw.nativeClientMissing = true
        hw.installed = false
        hw.authorized = false
        let monitor = hw.monitor(startMonitoring: true)
        drainCallbacks()
        XCTAssertEqual(monitor.chargeControlHold, .noMechanism)
        XCTAssertFalse(monitor.nativeLimitMode)
        XCTAssertTrue(monitor.controlsUnavailable)
        XCTAssertFalse(monitor.accountAuthorized)
        XCTAssertEqual(hw.installs, 0, "No admin prompt for a helper that could do nothing")
        XCTAssertEqual(hw.writes, [])
        XCTAssertNotNil(monitor.state, "Battery information still flows")
        // Every control path declines without a misleading error, and the
        // sleep hooks and quit write nothing: nothing of ours is in force.
        monitor.toggleCharging()
        for _ in 0..<3 { monitor.refresh() }
        monitor.prepareForSleep()
        monitor.resumeAfterWake()
        monitor.restoreBeforeTermination()
        drainCallbacks()
        XCTAssertEqual(hw.writes, [])
        XCTAssertEqual(hw.installs, 0)
        XCTAssertNil(monitor.lastError)
    }

    func testNoMechanism_WhenPmsetCannotReportLimits_KeepsALeftoverHelperRevocable() {
        let hw = Hardware()
        hw.chteMissing = true
        hw.limitsReadable = false
        let monitor = hw.monitor(startMonitoring: true)
        drainCallbacks()
        XCTAssertEqual(monitor.chargeControlHold, .noMechanism)
        XCTAssertFalse(monitor.nativeLimitMode)
        XCTAssertEqual(hw.writes, [], "No launch cleanup, no watchdog")
        XCTAssertTrue(monitor.accountAuthorized, "A helper an earlier version installed is still this account's to revoke")
    }

    /// `pmset -g battlimit` can fail for a moment like any process. That
    /// must not pass for a macOS without the charge limit for the whole
    /// session: the decision is made again at every poll.
    func testNoMechanism_APmsetReadThatRecoversTakesChargeControlAtALaterPoll() {
        let hw = Hardware()
        hw.percentage = 50
        hw.chteMissing = true
        hw.limitsReadable = false
        let monitor = hw.monitor(startMonitoring: true)
        drainCallbacks()
        XCTAssertEqual(monitor.chargeControlHold, .noMechanism)
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(monitor.chargeControlHold, .noMechanism)
        XCTAssertEqual(hw.writes, [], "Still nothing while pmset keeps failing")
        hw.limitsReadable = true
        monitor.refresh()
        awaitCondition { hw.writes.count >= 3 }
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertTrue(monitor.nativeLimitMode)
        XCTAssertEqual(Array(hw.writes.prefix(3)), ["nodischarge", "native-limit-release", "spawn-watchdog:\(pid)"],
                       "Activation runs as it would have at launch")
    }

    func testMechanism_CHTEWinsWhereBothExist() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = hw.monitor(startMonitoring: true)
        awaitCondition { hw.writes.count >= 3 }
        XCTAssertFalse(monitor.nativeLimitMode)
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertEqual(hw.writes.prefix(3), ["nodischarge", "inhibit", "spawn-watchdog:\(pid)"])
    }

    func testMechanism_AnUnansweredProbeIsRepeatedBeforeTheMechanismIsDecided() {
        let hw = Hardware()
        hw.percentage = 50
        hw.chteUnansweredProbes = 2
        let monitor = hw.monitor(startMonitoring: true)
        awaitCondition { hw.writes.count >= 3 }
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertFalse(monitor.nativeLimitMode, "Two failed reads did not pass for firmware without CHTE")
        XCTAssertEqual(hw.writes.prefix(3), ["nodischarge", "inhibit", "spawn-watchdog:\(pid)"])
    }

    func testMechanism_AnSMCThatKeepsNotAnsweringHoldsChargeControlUntilItDoes() {
        let hw = Hardware()
        hw.percentage = 50
        hw.installed = false
        hw.authorized = false
        // Three probes per activation: the launch's, then the first poll's,
        // which asks again at once.
        hw.chteUnansweredProbes = 6
        let monitor = hw.monitor(startMonitoring: true)
        drainCallbacks()
        XCTAssertEqual(monitor.chargeControlHold, .mechanismUnknown)
        XCTAssertTrue(monitor.controlsUnavailable)
        XCTAssertFalse(monitor.nativeLimitMode)
        XCTAssertEqual(hw.installs, 0, "No admin prompt while nothing could be written")
        XCTAssertEqual(hw.writes, [])
        monitor.toggleCharging()
        drainCallbacks()
        XCTAssertEqual(hw.writes, [])
        XCTAssertEqual(hw.installs, 0)
        XCTAssertNil(monitor.lastError, "The status line already explains the hold")
        // The SMC answers at a later poll: activation runs as it would have
        // at launch, prompt and cleanup included.
        monitor.refresh()
        awaitCondition { hw.writes.count >= 3 }
        XCTAssertNil(monitor.chargeControlHold)
        XCTAssertEqual(hw.installs, 1)
        XCTAssertEqual(hw.writes.prefix(3), ["nodischarge", "inhibit", "spawn-watchdog:\(pid)"])
        XCTAssertTrue(monitor.chargingPaused)
    }

    // MARK: - Launch cleanup retry

    func testLaunchCleanup_AFailedRestoreIsRetriedUntilItSucceeds() {
        let hw = Hardware()
        hw.percentage = 50
        hw.fail("nodischarge")
        let monitor = hw.monitor(startMonitoring: true)
        drainCallbacks()
        XCTAssertEqual(hw.writes, ["nodischarge", "inhibit", "spawn-watchdog:\(pid)"])
        XCTAssertEqual(monitor.recoveryWarning, BatteryMonitor.cleanupWarning)
        // The next polls run the state machine, not the retry.
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes.count, 3)
        // Past the interval: one attempt, which fails; the warning stays.
        hw.clock = hw.clock.addingTimeInterval(130)
        monitor.refresh()
        awaitCondition { hw.writes.count == 4 }
        drainCallbacks()
        XCTAssertEqual(hw.writes.last, "nodischarge")
        XCTAssertEqual(monitor.recoveryWarning, BatteryMonitor.cleanupWarning)
        monitor.refresh()
        drainCallbacks()
        XCTAssertEqual(hw.writes.count, 4, "Not again before the next interval")
        // pmset answers again: the restore lands, a watchdog replaces the
        // one it retired, and the warning clears.
        hw.stopFailing("nodischarge")
        hw.clock = hw.clock.addingTimeInterval(130)
        monitor.refresh()
        awaitCondition { hw.writes.count >= 6 && monitor.recoveryWarning == nil }
        XCTAssertEqual(Array(hw.writes.suffix(2)), ["nodischarge", "spawn-watchdog:\(pid)"])
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes.count, 6)
    }

    // MARK: - Native mode: unconfirmed limits and a missing watchdog

    func testNativeMode_TurningAutoChargeOffAfterADriftedLimitStillReleases() {
        let hw = Hardware()
        hw.percentage = 50
        let monitor = nativeMonitor(hw)
        for _ in 0..<5 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(monitor.lastHealthCheckStatus, "pass")
        // Something else moved the limit; past the settle window the check
        // forgets the target so the next poll re-issues it.
        hw.registered = [40]
        hw.clock = hw.clock.addingTimeInterval(200)
        monitor.refresh()
        drainCallbacks()
        XCTAssertEqual(monitor.lastHealthCheckStatus, "FAIL")
        // Auto Charge goes off before that poll: nothing cached is not the
        // same as released, so the release is still issued.
        monitor.autoManageEnabled = false
        monitor.refresh()
        awaitCondition { hw.writes.count == 5 && hw.writes.last == "native-limit-release" }
        XCTAssertEqual(hw.registered, [])
        XCTAssertFalse(monitor.chargingPaused)
        hw.clock = hw.clock.addingTimeInterval(200)
        for _ in 0..<2 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(monitor.lastHealthCheckStatus, "pass")
        XCTAssertEqual(hw.writes.count, 5, "One release at launch, one now, nothing more")
    }

    func testNativeMode_ALaunchReleaseThatFailedIsRetriedByTheFirstPollEvenWithAutoChargeOff() {
        let hw = Hardware()
        hw.preferences.values["autoManageEnabled"] = false
        hw.percentage = 50
        hw.chteMissing = true
        hw.registered = [40]   // a crashed session's hold, still enforced
        hw.fail("native-limit-release")
        let monitor = hw.monitor(startMonitoring: true)
        awaitCondition { hw.writes.count >= 4 }
        drainCallbacks()
        XCTAssertEqual(hw.writes, ["nodischarge", "native-limit-release", "spawn-watchdog:\(pid)", "native-limit-release"],
                       "Nothing cached is not the same as released: the first poll releases again")
        XCTAssertNotNil(monitor.lastError)
        // The helper recovers: the release lands and the polls go quiet.
        hw.stopFailing("native-limit-release")
        monitor.refresh()
        awaitCondition { hw.writes.count == 5 && monitor.lastError == nil }
        XCTAssertEqual(hw.registered, [])
        for _ in 0..<3 { monitor.refresh() }
        drainCallbacks()
        XCTAssertEqual(hw.writes.count, 5)
        XCTAssertEqual(monitor.lastHealthCheckStatus, "pass")
    }

    func testNativeMode_AFailedWatchdogSpawnIsRetriedBeforeEachWriteAndReported() {
        let hw = Hardware()
        hw.percentage = 50
        hw.chteMissing = true
        hw.fail("spawn-watchdog:\(pid)")
        let monitor = hw.monitor(startMonitoring: true)
        awaitCondition { hw.writes.count >= 5 }
        drainCallbacks()
        XCTAssertEqual(hw.writes, ["nodischarge", "native-limit-release", "spawn-watchdog:\(pid)",
                                   "spawn-watchdog:\(pid)", "native-limit:50"],
                       "The limit is written without the safety net rather than withheld")
        XCTAssertTrue(monitor.chargingPaused)
        monitor.refresh()
        drainCallbacks()
        XCTAssertEqual(monitor.recoveryWarning, BatteryMonitor.watchdogMissingWarning)
        // The helper manages a spawn again: the next write is covered and
        // the warning clears.
        hw.stopFailing("spawn-watchdog:\(pid)")
        hw.percentage = 51
        monitor.refresh()
        awaitCondition { hw.writes.last == "native-limit:51" }
        monitor.refresh()
        drainCallbacks()
        XCTAssertEqual(Array(hw.writes.suffix(2)), ["spawn-watchdog:\(pid)", "native-limit:51"])
        XCTAssertNil(monitor.recoveryWarning)
        hw.percentage = 52
        monitor.refresh()
        awaitCondition { hw.writes.last == "native-limit:52" }
        XCTAssertEqual(hw.writes.count, 8, "A running watchdog is not spawned again")
    }

    // MARK: - Keep Awake display option

    // Keep Awake is a paid feature (2026-10-16), so every session below runs
    // on a paid copy; testKeepAwakeNeedsThePaidLicense covers the lock.

    func testKeepAwakeDisplay_PersistsAcrossRestartWithItsSessionAndDefaultsToOff() {
        let hw = Hardware()
        XCTAssertFalse(hw.monitor(license: .paid).keepAwakeDisplay, "Off until the user confirms it")
        hw.preferences.values["keepAwakeEnabled"] = true
        hw.preferences.values["keepAwakeDisplay"] = true
        let monitor = hw.monitor(license: .paid)
        XCTAssertTrue(monitor.keepAwakeEnabled)
        XCTAssertTrue(monitor.keepAwakeDisplay, "A restart mid-session resumes the same kind of hold")
        XCTAssertEqual(hw.prompts, [], "Resuming the owner's own choice asks nothing")
        monitor.turnOffKeepAwakeDisplay()
        XCTAssertEqual(hw.preferences.values["keepAwakeDisplay"] as? Bool, false)
        XCTAssertFalse(hw.monitor(license: .paid).keepAwakeDisplay)
    }

    func testKeepAwakeDisplay_RefusedWhileTheToggleIsOff() {
        let hw = Hardware(), monitor = hw.monitor(license: .paid)
        var ends: [BatteryMonitor.KeepAwakeDisplayRequest] = []
        monitor.requestKeepAwakeDisplay { ends.append($0) }
        XCTAssertEqual(ends, [.noSession], "An option of the running session only")
        XCTAssertFalse(monitor.keepAwakeDisplay)
        XCTAssertNil(hw.preferences.values["keepAwakeDisplay"])
        XCTAssertEqual(hw.prompts, [], "Nothing to turn on, so the owner is not asked")
        monitor.setKeepAwake(true)
        monitor.requestKeepAwakeDisplay { ends.append($0) }
        XCTAssertEqual(ends, [.noSession, .on])
        XCTAssertTrue(monitor.keepAwakeDisplay)
        XCTAssertEqual(hw.prompts, [BatteryMonitor.keepAwakeDisplayReason])
    }

    func testKeepAwakeDisplay_TurnsOnOnlyWhenTheOwnerAuthenticates() {
        let hw = Hardware(), monitor = hw.monitor(license: .paid)
        monitor.setKeepAwake(true)
        var ends: [BatteryMonitor.KeepAwakeDisplayRequest] = []
        hw.ownerAnswer = .cancelled
        monitor.requestKeepAwakeDisplay { ends.append($0) }
        XCTAssertEqual(ends, [.declined])
        XCTAssertFalse(monitor.keepAwakeDisplay)
        XCTAssertNil(hw.preferences.values["keepAwakeDisplay"], "A declined prompt persists nothing")
        hw.ownerAnswer = .failed("Passcode not set.")
        monitor.requestKeepAwakeDisplay { ends.append($0) }
        XCTAssertEqual(ends, [.declined, .failed("Passcode not set.")])
        XCTAssertFalse(monitor.keepAwakeDisplay)
        hw.ownerAnswer = .granted
        monitor.requestKeepAwakeDisplay { ends.append($0) }
        XCTAssertEqual(ends, [.declined, .failed("Passcode not set."), .on])
        XCTAssertTrue(monitor.keepAwakeDisplay)
        XCTAssertEqual(hw.preferences.values["keepAwakeDisplay"] as? Bool, true)
        XCTAssertFalse(monitor.keepAwakeDisplayAuthenticating)
        XCTAssertEqual(hw.prompts.count, 3, "Every request prompts afresh")
        // Already on there is nothing to confirm, and the way off never asks.
        monitor.requestKeepAwakeDisplay { ends.append($0) }
        XCTAssertEqual(ends.last, .on)
        monitor.turnOffKeepAwakeDisplay()
        XCTAssertFalse(monitor.keepAwakeDisplay)
        XCTAssertEqual(hw.preferences.values["keepAwakeDisplay"] as? Bool, false)
        XCTAssertEqual(hw.prompts.count, 3)
    }

    func testKeepAwakeDisplay_PromptOutlivingTheSessionTurnsNothingOn() {
        let hw = Hardware(), monitor = hw.monitor(license: .paid)
        monitor.refresh()
        monitor.setKeepAwake(true)
        hw.ownerAnswer = nil
        var ends: [BatteryMonitor.KeepAwakeDisplayRequest] = []
        monitor.requestKeepAwakeDisplay { ends.append($0) }
        XCTAssertTrue(monitor.keepAwakeDisplayAuthenticating)
        XCTAssertEqual(ends, [])
        // A second request while the prompt is up gets no second prompt.
        monitor.requestKeepAwakeDisplay { ends.append($0) }
        XCTAssertEqual(ends, [.declined])
        XCTAssertEqual(hw.prompts.count, 1)
        // Unplugged before the owner answers: the session is over, and a
        // confirmation that arrives now turns nothing on.
        hw.connected = false
        monitor.refresh()
        XCTAssertFalse(monitor.keepAwakeEnabled)
        hw.answerPrompt(.granted)
        XCTAssertEqual(ends, [.declined, .noSession])
        XCTAssertFalse(monitor.keepAwakeDisplay)
        XCTAssertFalse(monitor.keepAwakeDisplayAuthenticating)
        XCTAssertNotEqual(hw.preferences.values["keepAwakeDisplay"] as? Bool, true)
        // The next session asks again from scratch.
        hw.connected = true
        monitor.refresh()
        monitor.setKeepAwake(true)
        hw.ownerAnswer = .granted
        monitor.requestKeepAwakeDisplay { ends.append($0) }
        XCTAssertEqual(ends.last, .on)
        XCTAssertTrue(monitor.keepAwakeDisplay)
        XCTAssertEqual(hw.prompts.count, 2)
    }

    func testKeepAwakeDisplay_OffWithoutASessionAtLaunch() {
        // A build that persisted the option on its own may leave it on with
        // the toggle off; the invariant is restored at launch.
        let hw = Hardware()
        hw.preferences.values["keepAwakeDisplay"] = true
        XCTAssertFalse(hw.monitor(license: .paid).keepAwakeDisplay)
        XCTAssertEqual(hw.preferences.values["keepAwakeDisplay"] as? Bool, false)
        // Same for a session that expired while the app was not running.
        hw.preferences.values["keepAwakeEnabled"] = true
        hw.preferences.values["keepAwakeDeadline"] = Date().addingTimeInterval(-60).timeIntervalSince1970
        hw.preferences.values["keepAwakeDisplay"] = true
        let monitor = hw.monitor(license: .paid)
        XCTAssertFalse(monitor.keepAwakeEnabled)
        XCTAssertFalse(monitor.keepAwakeDisplay)
        XCTAssertEqual(hw.preferences.values["keepAwakeDisplay"] as? Bool, false)
    }

    func testKeepAwake_TurningTheToggleOffTurnsTheDisplayOptionOff() {
        let hw = Hardware(), monitor = hw.monitor(license: .paid)
        monitor.setKeepAwake(true)
        monitor.requestKeepAwakeDisplay { _ in }
        monitor.setKeepAwake(false)
        XCTAssertFalse(monitor.keepAwakeDisplay)
        XCTAssertEqual(hw.preferences.values["keepAwakeDisplay"] as? Bool, false)
        XCTAssertEqual(hw.preferences.values["keepAwakeEnabled"] as? Bool, false)
    }

    func testKeepAwake_ExpiryTurnsBothOff() {
        let hw = Hardware()
        hw.preferences.values["keepAwakeEnabled"] = true
        hw.preferences.values["keepAwakeDisplay"] = true
        hw.preferences.values["keepAwakeDeadline"] = Date().addingTimeInterval(0.3).timeIntervalSince1970
        let monitor = hw.monitor(license: .paid)
        XCTAssertTrue(monitor.keepAwakeEnabled)
        monitor.refresh() // arms the expiry timer the init could not
        awaitCondition { !monitor.keepAwakeEnabled }
        XCTAssertFalse(monitor.keepAwakeDisplay)
        XCTAssertNil(monitor.keepAwakeDeadline)
        XCTAssertEqual(hw.preferences.values["keepAwakeDisplay"] as? Bool, false)
        XCTAssertNil(hw.preferences.values["keepAwakeDeadline"])
    }

    func testKeepAwake_UnpluggingEndsTheSessionAndReconnectingStartsNothing() {
        let hw = Hardware(), monitor = hw.monitor(license: .paid)
        monitor.refresh()
        monitor.setKeepAwake(true)
        monitor.requestKeepAwakeDisplay { _ in }
        hw.connected = false
        monitor.refresh()
        XCTAssertFalse(monitor.keepAwakeEnabled)
        XCTAssertFalse(monitor.keepAwakeDisplay)
        XCTAssertNil(monitor.keepAwakeDeadline)
        XCTAssertEqual(hw.preferences.values["keepAwakeEnabled"] as? Bool, false)
        XCTAssertEqual(hw.preferences.values["keepAwakeDisplay"] as? Bool, false)
        hw.connected = true
        monitor.refresh()
        XCTAssertFalse(monitor.keepAwakeEnabled, "Plugging back in starts nothing")
        XCTAssertFalse(monitor.keepAwakeDisplay)
    }

    func testKeepAwake_LaunchOnBatteryEndsAPersistedSession() {
        // The app crashed mid-session and relaunches unplugged: the first
        // poll does what the unplug would have done.
        let hw = Hardware()
        hw.connected = false
        hw.preferences.values["keepAwakeEnabled"] = true
        hw.preferences.values["keepAwakeDisplay"] = true
        let monitor = hw.monitor(license: .paid)
        XCTAssertTrue(monitor.keepAwakeEnabled, "Init cannot tell yet; the first poll decides")
        monitor.refresh()
        XCTAssertFalse(monitor.keepAwakeEnabled)
        XCTAssertFalse(monitor.keepAwakeDisplay)
        XCTAssertEqual(hw.preferences.values["keepAwakeEnabled"] as? Bool, false)
        XCTAssertEqual(hw.preferences.values["keepAwakeDisplay"] as? Bool, false)
    }

    func testKeepAwake_AFailedBatteryReadKeepsTheSession() {
        let hw = Hardware(), monitor = hw.monitor(license: .paid)
        monitor.refresh()
        monitor.setKeepAwake(true)
        monitor.requestKeepAwakeDisplay { _ in }
        hw.unreadable = true
        monitor.refresh()
        XCTAssertTrue(monitor.keepAwakeEnabled, "Unknown is not unplugged")
        XCTAssertTrue(monitor.keepAwakeDisplay)
        hw.unreadable = false
        monitor.refresh()
        XCTAssertTrue(monitor.keepAwakeEnabled)
    }

    // MARK: - Restarting the Keep Awake countdown

    /// A session that resumes with ten minutes of its four hours left, the
    /// way a relaunch mid-session leaves one.
    private func sessionWithTenMinutesLeft(_ hw: Hardware, display: Bool = false) -> BatteryMonitor {
        hw.preferences.values["keepAwakeEnabled"] = true
        hw.preferences.values["keepAwakeMinutes"] = 240
        hw.preferences.values["keepAwakeDeadline"] = Date().addingTimeInterval(10 * 60).timeIntervalSince1970
        if display { hw.preferences.values["keepAwakeDisplay"] = true }
        let monitor = hw.monitor(license: .paid)
        monitor.refresh()
        return monitor
    }

    /// The row's restart button: the running session gets its whole
    /// duration again from now, in one step (through 0.0.74 that took
    /// picking another duration and then the first one again). Only the
    /// deadline moves: the duration, the display option and the session
    /// stay, nobody is asked anything, and the menu bar countdown and the
    /// hover text follow.
    func testKeepAwakeRestart_GivesTheSessionItsWholeDurationAgain() throws {
        let hw = Hardware(), monitor = sessionWithTenMinutesLeft(hw, display: true)
        XCTAssertEqual(monitor.keepAwakeIndicator(), .init(display: true, time: "10m"))
        XCTAssertTrue(monitor.keepAwakeCountdownRestartable)

        monitor.restartKeepAwakeCountdown()
        let deadline = try XCTUnwrap(monitor.keepAwakeDeadline)
        XCTAssertEqual(deadline.timeIntervalSinceNow, 240 * 60, accuracy: 5)
        XCTAssertEqual(hw.preferences.values["keepAwakeDeadline"] as? Double, deadline.timeIntervalSince1970,
                       "Persisted with the change, so a crash right after keeps the restarted session")
        XCTAssertTrue(monitor.keepAwakeEnabled)
        XCTAssertEqual(monitor.keepAwakeMinutes, 240)
        XCTAssertTrue(monitor.keepAwakeDisplay, "The display option belongs to the session, which goes on")
        XCTAssertEqual(hw.prompts, [], "Moving the end of a session asks nothing, as in the duration menu")
        XCTAssertEqual(monitor.keepAwakeIndicator(), .init(display: true, time: "4h 00m"))
        let until = "until " + deadline.formatted(date: .omitted, time: .shortened)
        XCTAssertEqual(monitor.keepAwakeToolTip,
                       "Keep Awake \(until). The display is kept on, so the Mac does not lock on its own.")
        XCTAssertNotNil(monitor.keepAwakeIndicatorNextChange(now: Date()))

        // A relaunch resumes the restarted session, not the one before it
        // (CLAUDE.md requirement 3).
        let relaunched = hw.monitor(license: .paid)
        XCTAssertTrue(relaunched.keepAwakeEnabled)
        XCTAssertEqual(try XCTUnwrap(relaunched.keepAwakeDeadline).timeIntervalSince(deadline), 0, accuracy: 0.001)
        XCTAssertTrue(relaunched.keepAwakeDisplay)
        XCTAssertEqual(relaunched.keepAwakeIndicator(), .init(display: true, time: "4h 00m"))
    }

    /// The deadline the restart replaced no longer ends the session: its
    /// expiry timer is the new deadline's.
    func testKeepAwakeRestart_TheOldDeadlineNoLongerEndsTheSession() {
        let hw = Hardware()
        hw.preferences.values["keepAwakeEnabled"] = true
        hw.preferences.values["keepAwakeMinutes"] = 15
        hw.preferences.values["keepAwakeDeadline"] = Date().addingTimeInterval(0.4).timeIntervalSince1970
        let monitor = hw.monitor(license: .paid)
        monitor.refresh() // arms the expiry timer the init could not
        monitor.restartKeepAwakeCountdown()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.2)) // past the old deadline and its timer
        monitor.refresh()
        XCTAssertTrue(monitor.keepAwakeEnabled)
        XCTAssertEqual(monitor.keepAwakeDeadline?.timeIntervalSinceNow ?? 0, 15 * 60, accuracy: 5)
        monitor.setKeepAwake(false)
    }

    /// A restart is only ever that: it starts no session, leaves a Forever
    /// session as it is, and does nothing for a copy whose license no
    /// longer includes Keep Awake. The row shows its button by the same
    /// rule, so it is never there without doing something.
    func testKeepAwakeRestart_NothingWithoutACountdownToRestart() {
        let hw = Hardware(), monitor = hw.monitor(license: .paid)
        monitor.refresh()
        monitor.setKeepAwakeDuration(minutes: 60)
        XCTAssertFalse(monitor.keepAwakeCountdownRestartable, "No session")
        monitor.restartKeepAwakeCountdown()
        XCTAssertFalse(monitor.keepAwakeEnabled, "A restart never starts a session")
        XCTAssertNil(monitor.keepAwakeDeadline)
        XCTAssertNil(hw.preferences.values["keepAwakeDeadline"])

        monitor.setKeepAwakeDuration(minutes: 0)
        monitor.setKeepAwake(true)
        XCTAssertFalse(monitor.keepAwakeCountdownRestartable, "Forever has no countdown")
        monitor.restartKeepAwakeCountdown()
        XCTAssertTrue(monitor.keepAwakeEnabled)
        XCTAssertNil(monitor.keepAwakeDeadline, "Still Forever")
        XCTAssertNil(hw.preferences.values["keepAwakeDeadline"])

        // Timed again, through the menu: now there is a countdown.
        monitor.setKeepAwakeDuration(minutes: 30)
        XCTAssertTrue(monitor.keepAwakeCountdownRestartable)

        // The license stops including Keep Awake: the session ends, and a
        // restart that arrives anyway brings nothing back.
        monitor.licenseTier = .free
        XCTAssertFalse(monitor.keepAwakeEnabled)
        XCTAssertFalse(monitor.keepAwakeCountdownRestartable)
        monitor.restartKeepAwakeCountdown()
        XCTAssertFalse(monitor.keepAwakeEnabled)
        XCTAssertNil(monitor.keepAwakeDeadline)
    }

    /// Unplugged, with the poll that ends the session still to come: a
    /// restart in that moment ends it the way the poll would, it does not
    /// carry a session onto battery.
    func testKeepAwakeRestart_OnBatteryEndsTheSessionLikeThePollWould() {
        let hw = Hardware(), monitor = sessionWithTenMinutesLeft(hw)
        hw.connected = false
        monitor.state = hw.reading()
        monitor.restartKeepAwakeCountdown()
        XCTAssertFalse(monitor.keepAwakeEnabled)
        XCTAssertNil(monitor.keepAwakeDeadline)
        XCTAssertNil(hw.preferences.values["keepAwakeDeadline"])
    }

    // MARK: - The Keep Awake row

    /// The Keep Display On button is as tall as the duration menu beside
    /// it. Its label is a symbol alone, which is a point shorter than a
    /// line of text, and a bordered button is as tall as its label and its
    /// padding: through 0.0.74 the button was 19 points beside a menu and
    /// a switch of 20, its top edge a pixel low on a display of one pixel
    /// per point (the owner's report, 2027-01-01). TextLineSymbol gives
    /// the label a line's height. The first comparison is what that
    /// guarantees on any macOS; the menu is what the row needs of the
    /// macOS it runs on (20 points on 27.3, as is the switch, which only
    /// has its size inside a window and was measured there).
    func testTheKeepDisplayOnButtonIsAsTallAsTheMenuBesideIt() {
        func height<V: View>(_ view: V) -> CGFloat { NSHostingView(rootView: view).fittingSize.height }
        let symbol = height(Toggle(isOn: .constant(true)) { TextLineSymbol(systemName: "display") }
            .toggleStyle(.button).controlSize(.small))
        let text = height(Toggle(isOn: .constant(true)) { Text("4 hours") }
            .toggleStyle(.button).controlSize(.small))
        let menu = height(Picker("", selection: .constant(240)) { Text("4 hours").tag(240) }
            .pickerStyle(.menu).controlSize(.small).fixedSize())
        XCTAssertGreaterThan(symbol, 0)
        XCTAssertEqual(symbol, text, "A symbol-only button is what a text button of its size is")
        XCTAssertEqual(symbol, menu, "Level with the duration menu, above and below")
    }

    /// The restart button sits inside the row's height, so the panel is
    /// as tall with a countdown as without one: starting a session, or
    /// picking Forever, must not resize the panel under the pointer.
    func testTheRestartButtonDoesNotChangeThePanelsHeight() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ampere-panel-restart-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: folder.appendingPathComponent("registration").path))
        let registration = RegistrationManager(defaults: defaults, deviceSerial: "TESTSERIAL")
        let hw = Hardware(), monitor = hw.monitor(license: .paid)
        monitor.state = hw.reading()
        let host = NSHostingView(rootView: ContentView(monitor: monitor, registration: registration))
        let off = host.fittingSize

        monitor.setKeepAwakeDuration(minutes: 240)
        monitor.setKeepAwake(true)
        XCTAssertTrue(monitor.keepAwakeCountdownRestartable)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertEqual(host.fittingSize, off, "A timed session: the end time and the restart button")

        monitor.setKeepAwakeDuration(minutes: 0)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertEqual(host.fittingSize, off, "Forever: neither")
        monitor.setKeepAwake(false)

        let button = NSHostingView(rootView: KeepAwakeRestartButton(duration: "4 hours") {}).fittingSize
        XCTAssertLessThanOrEqual(button.height, 20, "Inside the row's controls, which are 20 points tall")
    }

    /// The Keep Awake row sits halfway between the line above it and the
    /// line below it, and so does the free license's row or note under
    /// it. Through 0.0.75 the line closing each of these rows had 8
    /// points of its own above it, left from a layout whose last row had
    /// use for them: 16 points over the Keep Awake row and 24 under it,
    /// so it read as sitting high (the owner's report, 2027-01-01). Read
    /// off the drawn panel, as the report was: a line is a pixel row in
    /// one color from margin to margin, and a row is whatever else shows
    /// between two of them. Within a point, since a line of text has
    /// nothing over its capitals and a descender under them.
    func testTheKeepAwakeRowAndTheRowUnderItSitHalfwayBetweenTheirLines() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ampere-panel-rows-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let day = 24.0 * 3600, now = Date().timeIntervalSince1970
        // The report's picture (a paid license and a timed session), a
        // free license inside its first month, and that month over with
        // its note still up: each with the rows it has under the charge
        // controls, the footer's line closing the last. No address is
        // stored, so none of the three ever asks the license server.
        let scenes: [(name: String, license: LicenseTier, stored: [String: Any], rows: [String])] = [
            ("paid", .paid, ["registration.active": true], ["Keep Awake"]),
            ("first month", .freeFull, ["registration.active": true, "registration.free": true,
                                         "registration.fullUntil": now + 20 * day],
             ["Keep Awake", "the first month's row"]),
            ("month over", .free, ["registration.active": true, "registration.free": true,
                                    "registration.fullUntil": now - 2 * day, "registration.fullEndedNotice": true],
             ["Keep Awake, locked", "the note"]),
        ]
        for scene in scenes {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: folder.appendingPathComponent(scene.name).path))
            for (key, value) in scene.stored { defaults.set(value, forKey: key) }
            let registration = RegistrationManager(defaults: defaults, deviceSerial: "TESTSERIAL")
            XCTAssertEqual(registration.tier, scene.license, scene.name)
            let hw = Hardware(), monitor = hw.monitor(license: scene.license)
            monitor.state = hw.reading()
            if scene.license == .paid {
                monitor.setKeepAwakeDuration(minutes: 240)
                monitor.setKeepAwake(true)
            }
            defer { monitor.setKeepAwake(false) }

            // The panel in the light appearance, one pixel to the point.
            let host = NSHostingView(rootView: ContentView(monitor: monitor, registration: registration))
            host.appearance = NSAppearance(named: .aqua)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let width = Int(host.bounds.width), height = Int(host.bounds.height)
            let picture = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            host.cacheDisplay(in: host.bounds, to: picture)
            let bytes = try XCTUnwrap(picture.bitmapData), stride = picture.bytesPerRow
            func color(_ x: Int, _ y: Int) -> (Int, Int, Int) {
                let at = y * stride + x * 4
                return (Int(bytes[at]), Int(bytes[at + 1]), Int(bytes[at + 2]))
            }

            // Each pixel row, read between the margins the lines keep (16
            // points a side): nothing, a line, or something else. A pixel
            // shows when it is further from the color at the row's left
            // edge than the faint rim of a control's shadow is.
            enum Row { case empty, line, ink }
            let span = 18..<(width - 18)
            let rows: [Row] = (0..<height).map { y in
                let ground = color(0, y), first = color(span.lowerBound, y)
                var shows = false, oneColor = true
                for x in span {
                    let here = color(x, y)
                    if abs(here.0 - ground.0) > 12 || abs(here.1 - ground.1) > 12 || abs(here.2 - ground.2) > 12 {
                        shows = true
                    }
                    if here != first { oneColor = false }
                }
                return !shows ? .empty : oneColor ? .line : .ink
            }
            let lines = rows.indices.filter { rows[$0] == .line }
            guard lines.count > scene.rows.count else {
                XCTFail("\(scene.name): \(lines.count) lines drawn, with \(scene.rows.count) rows to find between them")
                continue
            }
            let closing = lines.suffix(scene.rows.count)
            for (row, (upper, lower)) in zip(scene.rows, zip(lines.suffix(scene.rows.count + 1), closing)) {
                let ink = ((upper + 1)..<lower).filter { rows[$0] == .ink }
                guard let top = ink.first, let bottom = ink.last else {
                    XCTFail("\(scene.name): nothing drawn for \(row)")
                    continue
                }
                let over = top - upper - 1, under = lower - bottom - 1
                XCTAssertEqual(Double(over), Double(under), accuracy: 1,
                               "\(scene.name), \(row): \(over) points over it, \(under) under it")
            }
        }
    }

    // MARK: - Keep Awake in the menu bar

    /// What the menu bar item shows follows the session the way the
    /// panel's row does: nothing without one, the cup or the display
    /// symbol with one, and a timed session's remaining time unless it is
    /// switched off. The hover line and the countdown's next redraw come
    /// and go with it.
    func testKeepAwakeIndicator_FollowsTheSession() throws {
        let hw = Hardware(), monitor = hw.monitor(license: .paid)
        monitor.refresh()
        XCTAssertNil(monitor.keepAwakeIndicator())
        XCTAssertNil(monitor.keepAwakeToolTip)
        XCTAssertNil(monitor.keepAwakeIndicatorNextChange(now: Date()))

        monitor.setKeepAwakeDuration(minutes: 60)
        monitor.setKeepAwake(true)
        XCTAssertEqual(monitor.keepAwakeIndicator(), .init(display: false, time: "1h 00m"))
        let next = try XCTUnwrap(monitor.keepAwakeIndicatorNextChange(now: Date()))
        XCTAssertGreaterThan(next, 0)
        XCTAssertLessThanOrEqual(next, 60)
        let until = "until " + (try XCTUnwrap(monitor.keepAwakeDeadline)).formatted(date: .omitted, time: .shortened)
        XCTAssertEqual(monitor.keepAwakeToolTip, "Keep Awake \(until). The display still sleeps on its own schedule.")

        monitor.requestKeepAwakeDisplay { _ in }
        XCTAssertEqual(monitor.keepAwakeIndicator(), .init(display: true, time: "1h 00m"))
        XCTAssertEqual(monitor.keepAwakeToolTip,
                       "Keep Awake \(until). The display is kept on, so the Mac does not lock on its own.")

        monitor.showMenuBarKeepAwakeTime = false
        XCTAssertEqual(monitor.keepAwakeIndicator(), .init(display: true, time: nil), "The symbol stays")
        XCTAssertNil(monitor.keepAwakeIndicatorNextChange(now: Date()), "No time shown, no redraw to arm")
        monitor.showMenuBarKeepAwakeTime = true

        monitor.setKeepAwakeDuration(minutes: 0)
        XCTAssertEqual(monitor.keepAwakeIndicator(), .init(display: true, time: nil), "Forever has no time to show")
        XCTAssertNil(monitor.keepAwakeIndicatorNextChange(now: Date()))
        XCTAssertEqual(monitor.keepAwakeToolTip,
                       "Keep Awake until turned off. The display is kept on, so the Mac does not lock on its own.")

        hw.connected = false
        monitor.refresh()
        XCTAssertNil(monitor.keepAwakeIndicator(), "Unplugging ends the session and takes its symbol along")
        XCTAssertNil(monitor.keepAwakeToolTip)
    }

    /// A restart mid-session shows the same symbol and what is left of the
    /// session, not a fresh countdown.
    func testKeepAwakeIndicator_ResumesWithTheSessionAfterARestart() {
        let hw = Hardware()
        hw.preferences.values["keepAwakeEnabled"] = true
        hw.preferences.values["keepAwakeDisplay"] = true
        hw.preferences.values["keepAwakeMinutes"] = 120
        hw.preferences.values["keepAwakeDeadline"] = Date().addingTimeInterval(45 * 60 - 5).timeIntervalSince1970
        XCTAssertEqual(hw.monitor(license: .paid).keepAwakeIndicator(), .init(display: true, time: "45m"))
    }

    /// The Settings switch for the time defaults to on and survives a
    /// restart, whatever license the copy then holds.
    func testShowMenuBarKeepAwakeTime_DefaultsToOnAndPersists() {
        let hw = Hardware()
        let monitor = hw.monitor(license: .paid)
        XCTAssertTrue(monitor.showMenuBarKeepAwakeTime)
        monitor.showMenuBarKeepAwakeTime = false
        XCTAssertEqual(hw.preferences.values["showMenuBarKeepAwakeTime"] as? Bool, false)
        XCTAssertFalse(hw.monitor(license: .paid).showMenuBarKeepAwakeTime, "A restart keeps the choice")
        XCTAssertFalse(hw.monitor(license: .free).showMenuBarKeepAwakeTime, "And a lapsed license does not reset it")
    }

    // MARK: - The settings window

    /// Auto Charge is switched from the settings window, where the panel's
    /// status line is not in view. Turning it on takes the mode at once
    /// and asks for the helper where the account has to grant it again;
    /// while that prompt is up the window's notice says charge control is
    /// frozen, and a declined prompt takes the mode back and leaves the
    /// reason as the notice.
    func testAutoChargeSwitch_ADeclinedPromptTakesTheModeBackAndSaysWhy() {
        let hw = Hardware()
        let (monitor, afterRevoke) = revokedMonitor(hw, .lastAccount)
        XCTAssertNil(monitor.chargeControlNotice, "Nothing to say after a Revoke that went through")
        hw.installSucceeds = false
        let prompt = hw.blockInstall()
        let answered = turnAutoChargeOn(monitor)
        awaitEntered(prompt)
        XCTAssertTrue(monitor.autoManageEnabled, "The switch shows on while the prompt is up")
        XCTAssertTrue(monitor.adminPromptUp, "and takes no input meanwhile")
        XCTAssertEqual(monitor.chargeControlNotice?.kind, .hold)
        XCTAssertEqual(monitor.chargeControlNotice?.text,
                       "Charge control is frozen while the admin password prompt is open. It goes on once the prompt is answered or cancelled.")
        prompt.release.signal()
        wait(for: [answered], timeout: 3)
        drainCallbacks()
        XCTAssertFalse(monitor.autoManageEnabled)
        XCTAssertFalse(monitor.adminPromptUp)
        XCTAssertEqual(monitor.chargeControlNotice,
                       .init(text: "Admin access required for auto charge", kind: .error))
        XCTAssertEqual(hw.preferences.values["autoManageEnabled"] as? Bool, false, "A restart finds the mode off")
        XCTAssertEqual(hw.writes.count, afterRevoke, "Nothing was written for it")
    }

    /// The same switch with the prompt answered: the mode stays, the grant
    /// is acted on at once, and the window has nothing to report.
    func testAutoChargeSwitch_AGrantKeepsTheModeAndActsOnItAtOnce() {
        let hw = Hardware()
        let (monitor, afterRevoke) = revokedMonitor(hw, .lastAccount)
        let answered = turnAutoChargeOn(monitor)
        wait(for: [answered], timeout: 3)
        awaitCondition { monitor.chargingPaused }
        drainCallbacks()
        XCTAssertTrue(monitor.autoManageEnabled)
        XCTAssertTrue(monitor.accountAuthorized)
        XCTAssertEqual(hw.preferences.values["autoManageEnabled"] as? Bool, true)
        XCTAssertEqual(Array(hw.writes.dropFirst(afterRevoke)), ["inhibit"],
                       "Between the bounds the state machine holds, without waiting for a poll")
        XCTAssertNil(monitor.chargeControlNotice)
    }

    /// Turned off, the switch ends what auto mode had running (a charge to
    /// the upper bound resumes as plain charging) and clears an error that
    /// belonged to it.
    func testAutoChargeSwitch_OffEndsAutoModeAndClearsItsError() {
        let hw = Hardware()
        let monitor = chargingMonitor(hw)
        monitor.lastError = "Admin access required for auto charge"
        var settled = false
        monitor.setAutoManage(false) { settled = true }
        XCTAssertTrue(settled, "Nothing to wait for on the way off")
        XCTAssertFalse(monitor.autoManageEnabled)
        XCTAssertFalse(monitor.chargeToUpperBound)
        XCTAssertFalse(monitor.chargeToFull)
        XCTAssertNil(monitor.lastError)
        drainCallbacks()
        XCTAssertEqual(hw.preferences.values["autoManageEnabled"] as? Bool, false)
        XCTAssertFalse(hw.chargingInhibited, "Manual mode charges as macOS does")
        XCTAssertNil(monitor.chargeControlNotice)
    }

    /// The notice the settings window leads with, and the panel's status
    /// message too: each hold in its own words, a copy that stands by in
    /// grey, a hold in orange, and with no hold the last error in red.
    func testChargeControlNotice_NamesTheHoldOrTheLastError() {
        let managing = Hardware().monitor(startMonitoring: true)
        drainCallbacks()
        XCTAssertNil(managing.chargeControlNotice)
        managing.lastError = "Charge control failed — revoke and re-grant admin access"
        XCTAssertEqual(managing.chargeControlNotice,
                       .init(text: "Charge control failed — revoke and re-grant admin access", kind: .error))

        let standby = Hardware()
        standby.competing = "Ampere running as alice"
        let standingBy = standby.monitor(startMonitoring: true)
        XCTAssertEqual(standingBy.chargeControlNotice,
                       .init(text: "Charge control is in use by Ampere running as alice", kind: .standby))
        // The hold outranks an error: it is why nothing can be done.
        standingBy.removeSudoRule()
        XCTAssertNotNil(standingBy.lastError)
        XCTAssertEqual(standingBy.chargeControlNotice?.kind, .standby)

        let none = Hardware()
        none.chteMissing = true
        none.nativeClientMissing = true
        let noMechanism = none.monitor(startMonitoring: true)
        XCTAssertEqual(noMechanism.chargeControlHold, .noMechanism)
        XCTAssertEqual(noMechanism.chargeControlNotice?.kind, .hold)
        XCTAssertEqual(noMechanism.chargeControlNotice?.text.hasPrefix("Charge control unavailable:"), true)

        // Three probes per activation: the launch's, then the first poll's.
        let silent = Hardware()
        silent.chteUnansweredProbes = 6
        let unknown = silent.monitor(startMonitoring: true)
        drainCallbacks()
        XCTAssertEqual(unknown.chargeControlHold, .mechanismUnknown)
        XCTAssertEqual(unknown.chargeControlNotice,
                       .init(text: "Charge control on hold: the SMC did not answer. Ampere asks again at every poll.",
                             kind: .hold))

        let unlicensed = Hardware().monitor(startMonitoring: true, license: .unlicensed)
        XCTAssertEqual(unlicensed.chargeControlNotice,
                       .init(text: "Charge control needs a license: register one in the registration window, or quit",
                             kind: .hold))

        let declinedHardware = Hardware()
        declinedHardware.competing = "Ampere running as alice"
        declinedHardware.authorized = false
        declinedHardware.installSucceeds = false
        let declined = declinedHardware.monitor(startMonitoring: true)
        declinedHardware.competing = nil
        declined.refresh()
        drainCallbacks()
        XCTAssertEqual(declined.chargeControlHold, .accessDeclined)
        XCTAssertEqual(declined.chargeControlNotice,
                       .init(text: "Admin access required for charge control. Pause charging or re-enable Auto Charge to grant it.",
                             kind: .hold))
    }

    // MARK: - The panel's two forms

    /// Attached to the menu bar item, the panel leads with a row of its
    /// own: the app's name and the pin. Torn off it is a window, whose
    /// title bar says the name and which has nothing to pin: the same
    /// panel without that row (a line of text, pulled 8 points up, and the
    /// gap under it).
    func testThePanelsWindowFormIsTheAttachedOneWithoutItsHeaderRow() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ampere-panel-forms-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: folder.appendingPathComponent("registration").path))
        let registration = RegistrationManager(defaults: defaults, deviceSerial: "TESTSERIAL")
        let hw = Hardware()
        let monitor = hw.monitor(license: .paid)
        monitor.state = hw.reading()

        let attached = NSHostingView(rootView: ContentView(monitor: monitor, registration: registration)).fittingSize
        let window = NSHostingView(rootView: ContentView(monitor: monitor, registration: registration,
                                                         presentation: .window)).fittingSize
        XCTAssertEqual(attached.width, 580)
        XCTAssertEqual(window.width, 580)
        XCTAssertEqual(attached.height - window.height, 24, accuracy: 4)

        // In its window the view is told how tall it may be on the screen
        // it is on: as tall as its rows while they fit, that tall and
        // scrolling when they do not, and its own height again when the
        // window moves to a screen with room for them.
        let layout = PanelWindowLayout()
        let host = NSHostingView(rootView: ContentView(monitor: monitor, registration: registration,
                                                       presentation: .window, windowLayout: layout))
        host.sizingOptions = [.minSize, .intrinsicContentSize, .maxSize]
        XCTAssertEqual(host.fittingSize.height, window.height, accuracy: 1)
        XCTAssertEqual(host.fittingSize.width, 580)
        layout.maxHeight = 500
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertEqual(host.fittingSize.height, 500, accuracy: 1)
        XCTAssertEqual(host.fittingSize.width, 580)
        layout.maxHeight = window.height + 300
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertEqual(host.fittingSize.height, window.height, accuracy: 1)
    }

    /// The panel of a free license through its first month (the owner's
    /// call, 2026-12-31). While the month runs the two lock rows are gone
    /// (the bounds move, Keep Awake has its controls) and a row of its own
    /// names the two features, their last day and what that day changes;
    /// once the day is over the locks are back and a note says why, until
    /// it is dismissed, and then the panel is the plain free one. The
    /// panel's width never changes.
    func testThePanelOfAFreeLicense_ShowsItsFirstMonth_ThenANoteThatItIsOver() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ampere-panel-month-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: folder.appendingPathComponent("registration").path))
        defaults.set(true, forKey: "registration.active")
        defaults.set(true, forKey: "registration.free")
        defaults.set("ada@example.com", forKey: "registration.email")
        defaults.set("AMP-FREE1-00001", forKey: "registration.licenseKey")
        let until = try XCTUnwrap(LicenseFacts.moment("2027-01-31T20:00:00Z"))
        let end = RegistrationManager.fullEnd(for: until)
        var now = end.addingTimeInterval(-86_400 * 20)
        let registration = RegistrationManager(defaults: defaults, deviceSerial: "TESTSERIAL", now: { now })
        XCTAssertEqual(registration.tier, .free)

        let hw = Hardware()
        let monitor = hw.monitor(license: registration.tier)
        monitor.state = hw.reading()
        let host = NSHostingView(rootView: ContentView(monitor: monitor, registration: registration))
        let plain = host.fittingSize
        XCTAssertEqual(plain.width, 580)
        func settle() {
            monitor.licenseTier = registration.tier
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        }

        // The server names the month's end: the month runs.
        registration.applyVerification(["valid": true, "license": ["license_key": "AMP-FREE1-00001", "max_devices": 1, "device_count": 1, "is_trial": true, "full_until": "2027-01-31T20:00:00Z"]],
                                       askedUnder: registration.registrationGeneration)
        XCTAssertEqual(registration.tier, .freeFull)
        settle()
        XCTAssertFalse(monitor.chargeBoundsLocked)
        let running = host.fittingSize
        XCTAssertEqual(running.width, 580)
        // The month's row (a title and two lines of 12 point text, and the
        // divider above it) is taller than the lock row beneath the slider
        // that made way.
        XCTAssertGreaterThan(running.height, plain.height + 20)

        // The last week counts its days, in the row's own space.
        now = end.addingTimeInterval(-86_400 * 2 - 1)
        registration.settleTier()
        XCTAssertEqual(registration.fullDaysLeft, 3)
        XCTAssertEqual(IncludedMonthRow.counted(3), "3 days left.")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertEqual(host.fittingSize.width, 580)
        XCTAssertEqual(host.fittingSize.height, running.height, accuracy: 20)

        // The day is over: the locks are back, and the note says why.
        now = end
        registration.settleTier()
        XCTAssertEqual(registration.tier, .free)
        XCTAssertTrue(registration.fullEndedNotice)
        settle()
        XCTAssertTrue(monitor.chargeBoundsLocked)
        let noted = host.fittingSize
        XCTAssertEqual(noted.width, 580)
        XCTAssertGreaterThan(noted.height, plain.height + 40, "the note, under the rows a free license has")

        registration.dismissFullEndedNotice()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertEqual(host.fittingSize.height, plain.height, accuracy: 1, "dismissed: the panel of a free license")
        XCTAssertEqual(host.fittingSize.width, 580)
    }
}
