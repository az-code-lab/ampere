import XCTest
@testable import Ampere

/// Pins `ClockTimer`: a job runs at its time on the Mac's clock, whatever the
/// Mac did meanwhile. A `Timer` alone counts only the time the Mac is awake,
/// so the daily update check and the daily license check came round every
/// few days on a Mac that sleeps a lot.
///
/// Sleep cannot be had in a test, but what it does to a timer can: the
/// clock the tests hand over runs like the Mac's and is moved on by `shift`,
/// the time spent asleep, while the timer underneath knows nothing of it,
/// exactly as after a real sleep. The sign that the clock moved is posted to
/// a center of the test's own.
final class ClockTimerTests: XCTestCase {

    private static let sign = Notification.Name("ampere.tests.clock-moved")

    private var center: NotificationCenter!
    private var shift: TimeInterval = 0
    private var runs = 0

    override func setUp() {
        super.setUp()
        center = NotificationCenter()
        shift = 0
        runs = 0
    }

    private func clockTimer(wakeDelay: TimeInterval = 0.2) -> ClockTimer {
        ClockTimer(wakeDelay: wakeDelay,
                   now: { [unowned self] in Date().addingTimeInterval(self.shift) },
                   signs: [(center, Self.sign)]) { [unowned self] in self.runs += 1 }
    }

    func testRunsAtItsTime_Once() {
        let timer = clockTimer()
        timer.schedule(after: 0.6)
        XCTAssertNotNil(timer.due)
        turn(0.1)
        XCTAssertEqual(runs, 0, "not before its time")
        waitUntil(runs == 1)
        XCTAssertEqual(runs, 1)
        XCTAssertNil(timer.due, "nothing is scheduled until the job asks again")
        turn(0.4)
        XCTAssertEqual(runs, 1)
    }

    /// The case the class exists for. The job was due an hour from now, the
    /// Mac slept for two, and the timer underneath still has its hour to
    /// run, since its clock stood still.
    func testDueWhileTheMacSlept_RunsShortlyAfterTheWake_NotAtIt() {
        let timer = clockTimer(wakeDelay: 0.6)
        timer.schedule(after: 3600)
        shift = 7200
        center.post(name: Self.sign, object: nil)
        XCTAssertEqual(runs, 0, "not at the wake: the network is not back yet")
        turn(0.1)
        XCTAssertEqual(runs, 0)
        waitUntil(runs == 1)
        XCTAssertEqual(runs, 1, "and not after another hour of being awake")
        turn(0.3)
        XCTAssertEqual(runs, 1)
    }

    func testAWakeBeforeItsTime_RunsAtItsTimeByTheClock() {
        let timer = clockTimer()
        timer.schedule(after: 3600)
        let due = timer.due
        // Asleep for all of the hour but its last moments.
        shift = 3599.4
        center.post(name: Self.sign, object: nil)
        XCTAssertEqual(timer.due, due, "the time it is due does not move")
        turn(0.1)
        XCTAssertEqual(runs, 0, "not before its time")
        waitUntil(runs == 1)
        XCTAssertEqual(runs, 1, "the timer was set again for what the clock had left")
    }

    /// A clock set back while the timer runs gives no reason to run early:
    /// the timer fires with time still to go by the clock and sets itself
    /// anew.
    func testAClockSetBack_WaitsOutTheRest() {
        let timer = clockTimer()
        timer.schedule(after: 0.2)
        let due = timer.due
        shift = -3600
        turn(0.7)
        XCTAssertEqual(runs, 0)
        XCTAssertEqual(timer.due, due)
        // Set right again, and said so: the job is overdue and runs.
        shift = 0
        center.post(name: Self.sign, object: nil)
        waitUntil(runs == 1)
        XCTAssertEqual(runs, 1)
    }

    func testScheduledAgain_TheNewTimeTakesTheOldOnesPlace() {
        let timer = clockTimer()
        timer.schedule(after: 0.1)
        timer.schedule(after: 3600)
        turn(0.5)
        XCTAssertEqual(runs, 0, "the first time no longer counts")
        timer.schedule(after: 0.1)
        waitUntil(runs == 1)
        turn(0.4)
        XCTAssertEqual(runs, 1)
    }

    /// The daily jobs ask for their next run from inside the one that runs.
    func testAJobThatSchedulesItselfAgain_KeepsComingRound() {
        var timer: ClockTimer?
        var times = 0
        timer = ClockTimer(wakeDelay: 0.2, now: Date.init, signs: [(center, Self.sign)]) {
            times += 1
            if times < 3 { timer?.schedule(after: 0.05) }
        }
        timer?.schedule(after: 0.05)
        waitUntil(times == 3)
        XCTAssertEqual(times, 3)
        XCTAssertNil(timer?.due)
        timer = nil
    }

    func testReleased_NothingRuns_AndItsSignsAreNoLongerHeard() {
        var timer: ClockTimer? = clockTimer()
        timer?.schedule(after: 0.1)
        weak let released = timer
        timer = nil
        XCTAssertNil(released, "neither its timer nor its observers keep it alive")
        center.post(name: Self.sign, object: nil)
        turn(0.5)
        XCTAssertEqual(runs, 0)
    }

    /// What the app's own timers listen for: the Mac waking, and its clock
    /// being changed.
    func testTheSigns_AreAWakeAndAChangedClock() {
        let signs = ClockTimer.clockSigns
        XCTAssertEqual(signs.count, 2)
        XCTAssertTrue(signs.contains {
            $0.0 === NSWorkspace.shared.notificationCenter && $0.1 == NSWorkspace.didWakeNotification
        })
        XCTAssertTrue(signs.contains {
            $0.0 === NotificationCenter.default && $0.1 == .NSSystemClockDidChange
        })
        XCTAssertEqual(ClockTimer.wakeDelay, 30)
    }

    // MARK: Helpers

    /// Let the run loop turn for `seconds`, timers and all.
    private func turn(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func waitUntil(_ condition: @autoclosure () -> Bool, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }
}
