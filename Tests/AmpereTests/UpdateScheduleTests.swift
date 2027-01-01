import XCTest
@testable import Ampere

/// When the app looks for a newer release by itself: shortly after launch,
/// then about once a day on the Mac's clock, and about an hour after a
/// check that could not read the feed. The day used to be a day of the Mac
/// being awake (see `ClockTimer`), so a Mac that sleeps a lot went days
/// between checks and kept offering a release that was no longer current.
///
/// The feed is the stub's (`UpdateFeedStub`, in UpdateInstallTests.swift),
/// and the monitor is never started: the schedule is started by hand, with
/// times short enough for a test.
final class UpdateScheduleTests: XCTestCase {

    /// The time the Mac spent asleep, added to the clock the monitor reads.
    private var shift: TimeInterval = 0

    override func setUp() {
        super.setUp()
        shift = 0
        UpdateFeedStub.reset()
        URLProtocol.registerClass(UpdateFeedStub.self)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(UpdateFeedStub.self)
        super.tearDown()
    }

    func testTheTwoIntervals_AreAboutADayAndAboutAnHour() {
        XCTAssertEqual(BatteryMonitor.updateCheckInterval(reached: true), 22 * 3600 ..< 26 * 3600)
        XCTAssertEqual(BatteryMonitor.updateCheckInterval(reached: false), 50 * 60 ..< 70 * 60)
    }

    func testACheckThatReadTheFeed_OffersTheRelease_AndTheNextIsAboutADayOn() throws {
        UpdateFeedStub.answer = { _ in .text(200, UpdateFeedStub.cask(version: "0.0.75")) }
        let monitor = monitor(installed: "0.0.74")

        monitor.startUpdateChecks(firstAfter: 0.05)
        waitUntil(monitor.updateAvailable != nil)

        XCTAssertEqual(monitor.updateAvailable, UpdateFeedStub.update("0.0.75", sha: UpdateFeedStub.otherSHA))
        XCTAssertEqual(UpdateFeedStub.calls, [UpdateFeedStub.Call(path: UpdateFeedStub.feedPath, pastCache: false)])
        XCTAssertEqual(monitor.manualUpdateCheck, .none, "an automatic check says nothing in the footer")
        let wait = try XCTUnwrap(monitor.updateCheckDue).timeIntervalSinceNow
        XCTAssertTrue(wait > 22 * 3600 - 5 && wait < 26 * 3600, "\(wait)")
    }

    /// Offline at the check is the ordinary case for a laptop. It used to
    /// cost a day.
    func testACheckThatCouldNotReadTheFeed_IsTriedAgainInAboutAnHour() throws {
        UpdateFeedStub.answer = { _ in .offline }
        let monitor = monitor(installed: "0.0.74")

        monitor.startUpdateChecks(firstAfter: 0.05)
        waitUntil(UpdateFeedStub.calls.count == 1 && monitor.updateCheckDue != nil)

        XCTAssertNil(monitor.updateAvailable)
        XCTAssertEqual(monitor.manualUpdateCheck, .none, "and it fails without a word")
        let wait = try XCTUnwrap(monitor.updateCheckDue).timeIntervalSinceNow
        XCTAssertTrue(wait > 50 * 60 - 5 && wait < 70 * 60, "\(wait)")
    }

    /// The check after the first is due in about a day. The Mac sleeps for
    /// two, and its timer has counted none of that.
    func testACheckThatCameDueWhileTheMacSlept_RunsShortlyAfterTheWake() {
        UpdateFeedStub.answer = { _ in .text(200, UpdateFeedStub.cask(version: "0.0.74")) }
        let monitor = monitor(installed: "0.0.74")
        monitor.startUpdateChecks(firstAfter: 0.05, wakeDelay: 0.5)
        waitUntil(UpdateFeedStub.calls.count == 1 && monitor.updateCheckDue != nil)
        XCTAssertNil(monitor.updateAvailable)

        UpdateFeedStub.answer = { _ in .text(200, UpdateFeedStub.cask(version: "0.0.75")) }
        shift = 2 * 86_400
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(UpdateFeedStub.calls.count, 1, "not at the wake: the network is not back yet")
        waitUntil(monitor.updateAvailable != nil)

        XCTAssertEqual(UpdateFeedStub.calls.count, 2)
        XCTAssertEqual(monitor.updateAvailable?.version, "0.0.75", "the release that came out meanwhile is offered")
    }

    func testAClickedCheck_AsksPastTheCache_AndLeavesTheScheduleAsItIs() {
        UpdateFeedStub.answer = { _ in .text(200, UpdateFeedStub.cask(version: "0.0.74")) }
        let monitor = monitor(installed: "0.0.74")
        monitor.startUpdateChecks(firstAfter: 3600)
        let due = monitor.updateCheckDue
        XCTAssertNotNil(due)

        monitor.checkForUpdateNow()
        XCTAssertEqual(monitor.manualUpdateCheck, .checking)
        waitUntil(monitor.manualUpdateCheck == .upToDate)

        XCTAssertEqual(monitor.manualUpdateCheck, .upToDate)
        XCTAssertEqual(UpdateFeedStub.calls, [UpdateFeedStub.Call(path: UpdateFeedStub.feedPath, pastCache: true)])
        XCTAssertEqual(monitor.updateCheckDue, due)
    }

    /// An install settles the offer by an answer of its own from the feed,
    /// and the footer's progress row keys off the offer: the automatic check
    /// leaves it alone meanwhile, and still sets the check after it.
    func testACheckThatLandsDuringAnInstall_LeavesTheOfferAlone() {
        UpdateFeedStub.answer = { _ in .text(200, UpdateFeedStub.cask(version: "0.0.76")) }
        let monitor = monitor(installed: "0.0.74")
        let installing = UpdateFeedStub.update("0.0.75", sha: UpdateFeedStub.otherSHA)
        monitor.updateAvailable = installing
        monitor.updateState = .installing

        monitor.startUpdateChecks(firstAfter: 0.05)
        waitUntil(UpdateFeedStub.calls.count == 1 && monitor.updateCheckDue != nil)

        XCTAssertEqual(monitor.updateAvailable, installing)
        XCTAssertEqual(monitor.updateState, .installing)
    }

    // MARK: Helpers

    private func monitor(installed: String) -> BatteryMonitor {
        var io = BatteryMonitor.IO()
        io.battery = { XCTFail("battery read by the update check"); return nil }
        io.writeHelper = { _ in XCTFail("helper write by the update check"); return false }
        io.installHelper = { XCTFail("helper install by the update check"); return false }
        io.runAsAdmin = { _ in XCTFail("administrator command by the update check"); return .failed }
        io.updateFeed = UpdateFeedStub.feed
        io.installedVersion = { installed }
        io.runningMacOS = { "27.3.1" }
        io.now = { [unowned self] in Date().addingTimeInterval(self.shift) }
        return BatteryMonitor(license: .paid, defaults: MemoryBatteryPreferences(), io: io, startMonitoring: false)
    }

    private func waitUntil(_ condition: @autoclosure () -> Bool, timeout: TimeInterval = 10) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }
}
