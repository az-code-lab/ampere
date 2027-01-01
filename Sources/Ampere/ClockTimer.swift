import AppKit

/// Runs a job at a time on this Mac's clock.
///
/// A `Timer` alone does not do that. It keeps its deadline on a clock that
/// stops while the Mac sleeps (`mach_absolute_time`: read off the timer
/// object on macOS 27, and the one CoreFoundation's published source
/// compares against), so an interval of a day is a day of the Mac being
/// awake. On a laptop that sleeps sixteen hours out of twenty-four that
/// comes round every three days. The two jobs this runs, the update check
/// and the license check, are both meant to come round about once a day.
///
/// So the time the job is due is kept here, and the timer is set again by it
/// whenever the time on the Mac is no longer what the timer was set by: after
/// a wake from sleep, and after the clock is changed. A job that came due
/// while the Mac slept runs `wakeDelay` after the wake and not at it: both
/// jobs call a server, and the network is not back at that moment.
///
/// Made and used on the main thread; its timer runs on the main run loop.
final class ClockTimer {
    /// How long after a wake a job that came due during the sleep runs.
    static let wakeDelay: TimeInterval = 30

    /// What says the time on this Mac is no longer what a timer was set by.
    static var clockSigns: [(NotificationCenter, Notification.Name)] {
        [(NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification),
         (.default, .NSSystemClockDidChange)]
    }

    /// When the job runs next by the clock; nil while nothing is scheduled.
    private(set) var due: Date?

    private let wakeDelay: TimeInterval
    private let now: () -> Date
    private let job: () -> Void
    private var timer: Timer?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    /// `now` is the Mac's clock, or one a test sets. `signs` are the
    /// notifications that say the clock moved, which a test posts to a
    /// center of its own.
    init(wakeDelay: TimeInterval = ClockTimer.wakeDelay,
         now: @escaping () -> Date = Date.init,
         signs: [(NotificationCenter, Notification.Name)] = ClockTimer.clockSigns,
         job: @escaping () -> Void) {
        self.wakeDelay = wakeDelay
        self.now = now
        self.job = job
        observers = signs.map { center, name in
            (center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.clockMoved()
            })
        }
    }

    deinit {
        timer?.invalidate()
        for (center, observer) in observers { center.removeObserver(observer) }
    }

    /// Run the job `interval` seconds from now by the clock, in place of
    /// whatever was scheduled before.
    func schedule(after interval: TimeInterval) {
        due = now().addingTimeInterval(interval)
        arm()
    }

    /// The time on this Mac is no longer what the timer was set by. A job
    /// that is due by now waits `wakeDelay` more; one that is not has its
    /// timer set for what is left by the clock.
    private func clockMoved() {
        guard let due else { return }
        let now = now()
        if now >= due { self.due = now.addingTimeInterval(wakeDelay) }
        arm()
    }

    private func arm() {
        timer?.invalidate()
        timer = nil
        guard let due else { return }
        let wait = max(0, due.timeIntervalSince(now()))
        timer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            self?.fired()
        }
    }

    private func fired() {
        timer = nil
        guard let due else { return }
        // Early by the clock, which was set back since the timer was set:
        // the rest is waited out.
        guard now() >= due else {
            arm()
            return
        }
        self.due = nil
        job()
    }
}
