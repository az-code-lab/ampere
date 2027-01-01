import Foundation
import AppKit
import Shared
import Combine
import IOKit

/// The host Mac's serial number from the IOKit registry, or nil if
/// unavailable. The license server lists each Mac registered to a key by
/// this value.
func deviceSerialNumber() -> String? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault,
        IOServiceMatching("IOPlatformExpertDevice"))
    guard service != MACH_PORT_NULL else { return nil }
    defer { IOObjectRelease(service) }

    return IORegistryEntryCreateCFProperty(service,
        kIOPlatformSerialNumberKey as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue() as? String
}

/// What this copy's registration allows, decided by RegistrationManager and
/// mirrored into BatteryMonitor (the owner's call, 2026-10-16: a free license
/// for every user, Keep Awake for paying ones).
///
/// - `unlicensed`: no registration. The app shows its registration window
///   and nothing else, with Quit as the other way out (AppDelegate's gate);
///   charge control is on hold until a license, free or paid, is
///   registered (BatteryMonitor.ChargeControlHold.unlicensed).
/// - `free`: a free license, asked for in the registration window with a
///   name and an email address and registered with the key the server
///   mails. Charge control works in the default 40 to 60% range; the
///   bounds are locked and Keep Awake is not offered.
/// - `freeFull`: a free license inside its first month, which includes the
///   two things a paid key adds (the owner's call, 2026-12-31): custom
///   charge bounds and Keep Awake, through the day the license server names
///   (RegistrationManager.fullUntil). It is a free license all the same and
///   is shown as one; when that day is over the copy is on `free`, with
///   nothing asked of the server.
/// - `paid`: a bought key. Everything, custom charge bounds and Keep Awake
///   included. A registration made by a build from before the free license
///   stored no kind and is read as paid: every key before then was bought.
enum LicenseTier: Equatable {
    case unlicensed
    case free
    case freeFull
    case paid

    /// True while custom charge bounds and Keep Awake are this copy's to
    /// use: a paid key, or a free license inside its first month.
    var unlocksPaidFeatures: Bool { self == .paid || self == .freeFull }
}

/// What the license server says of a key, as far as the app uses it: the key
/// itself, whose it is, how many Macs it registers at once, how many it is
/// registered on, whether it is a free license's key or a bought one's, and
/// for a free license the moment its first month ends. Read off the key the
/// register call answers with, or the one the verify call wraps in its
/// verdict.
struct LicenseFacts: Equatable {
    /// The key itself, as the server spells it; nil when the server does
    /// not say (the free license's door never does: that key travels by
    /// mail alone). The registered window shows it, so the copy keeps the
    /// one the server names (RegistrationManager.applyVerification).
    var key: String?
    /// The licensee's name; nil when the server does not say.
    var name: String?
    /// How many Macs the key registers at once: the terms of the license
    /// model it was issued from, which the key keeps even when the model
    /// changes later. One when the server does not say, or says nonsense,
    /// the way the server itself reads an unsaid count.
    var maxDevices: Int
    /// How many Macs the key is registered on right now, the asking Mac
    /// included. Nil when the server does not say (one from before the count
    /// was sent) or says nonsense: never guessed, since a Mac that is
    /// registered is always one of them.
    var deviceCount: Int?
    /// True for a free license's key (the server's `is_trial`, the field
    /// DBClient's free trial travels under too). False when the server does
    /// not say: a key it says nothing about is a bought one, so a paid
    /// registration can never be read as a free one.
    var isFree: Bool
    /// The moment a free license's first month ends, the month that
    /// includes custom charge bounds and Keep Awake (the server's
    /// `full_until`). Nil when the server does not say, or says something
    /// that is no moment: a paid key has no such month, and a server from
    /// before the month says nothing of it.
    var fullUntil: Date?

    init(key: String? = nil, name: String?, maxDevices: Int, deviceCount: Int?, isFree: Bool = false,
         fullUntil: Date? = nil) {
        // An empty key is an unsaid one: it never replaces the key a copy holds.
        self.key = key.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        self.name = name
        self.maxDevices = max(1, maxDevices)
        self.deviceCount = deviceCount.flatMap { $0 >= 1 ? $0 : nil }
        self.isFree = isFree
        self.fullUntil = fullUntil
    }

    init(license: [String: Any]) {
        self.init(key: license["license_key"] as? String,
                  name: license["name"] as? String,
                  maxDevices: license["max_devices"] as? Int ?? 1,
                  deviceCount: license["device_count"] as? Int,
                  isFree: license["is_trial"] as? Bool ?? false,
                  fullUntil: (license["full_until"] as? String).flatMap(Self.moment))
    }

    /// A moment as the server writes one: "2027-01-31T15:04:05Z", with or
    /// without a fraction of a second. Nil for anything else.
    static func moment(_ text: String) -> Date? {
        if let whole = ISO8601DateFormatter().date(from: text) { return whole }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }
}

/// Client for the azcode license server.
///
/// Register adds this Mac to a key and binds the key to the email. A key
/// registers as many Macs at once as the server says for it (`maxDevices`):
/// a one-Mac key moves to the Mac that registers it, and a key with room for
/// several fills up and refuses a further Mac until one is deregistered here
/// or released under My Licenses at azcode.dev.
///
/// A free license (the owner's call, 2026-10-16; the same workflow as
/// DBClient's free trial, under another name and without the month) is
/// asked for with a name and an email address (`requestFreeLicense`). The
/// server issues a one-Mac key that never ends and mails it to the address,
/// never handing it to the app: the answer says the key is on its way, and
/// the key is entered under Registration Key, with the address, and
/// registered through the same register call a bought key takes, which is
/// what proves the address is the asker's. From then on it is a key like
/// any other to verify and deregister; the server says it is a free one
/// (`is_trial`) with every answer, and the copy keeps that as `isFree`, so
/// the panel can lock what a paid key unlocks (`tier`). One free license
/// per email address and one per Mac, for good once the key has registered
/// a Mac; a key that never registered anything is replaced by the next
/// request for its address or from its Mac, so a mistyped address costs
/// nothing; the same address asking again from the same Mac has the key
/// mailed again.
///
/// A free license's first month includes what a paid key adds, custom
/// charge bounds and Keep Awake (the owner's call, 2026-12-31). The server
/// keeps the moment the month ends with the license and starts the month
/// itself, the first time a build that reads the moment registers or checks
/// the key: every call here says this build does (`reads_full_until`), so a
/// free license from before the month gets its month at this build's first
/// check, and an earlier build, which would show nothing of it, uses none
/// of it up. The register and verify answers then carry the moment
/// (`full_until`) and the copy keeps it (`fullUntil`). The copy goes by the
/// day and by this Mac's own clock: both features are its to use through
/// the end of the day the moment falls on here (`fullEnd`), which is the
/// day the windows name, and when that day is over the copy moves to the
/// plain free tier by itself (`settleTier`), online or not.
///
/// Registration state (email, name, key, the key's room for Macs and the
/// Macs in use, active flag, whether the key is a free license's, and the
/// moment its first month ends) persists in UserDefaults so the app
/// restores it after a restart or crash.
/// The registered window shows the key (as DBClient's License pane does; the
/// owner's ask, 2026-12-25), so the key kept is the one the server names:
/// the register call's answer spells it, and every verify answer names the
/// key that holds this Mac, which replaces the one the copy held when the
/// two differ (a Mac on two keys of one address, say, where the server goes
/// by the later registration). The name, the Macs and the kind beside it
/// are that key's, so the window never shows one key's facts under another:
/// what an answer leaves out about another key is unknown from then on, not
/// carried over from the key before (applyVerification).
/// The server is the source of truth: a periodic verify (email + device
/// serial, no key) can flip the app back to unregistered if this Mac was
/// deregistered or released from the key, another Mac took its place on a
/// one-Mac key, or the license ended or was revoked. Network failures never
/// change local state — an offline Mac stays in its last known state rather
/// than losing its registration.
final class RegistrationManager: ObservableObject {
    @Published private(set) var isRegistered: Bool
    @Published private(set) var email: String
    @Published private(set) var name: String
    /// The key this copy holds, which the registered window shows under
    /// Registration Key: while this Mac is registered, the key that holds
    /// it, as the server last named it (the register answer, then every
    /// verify). Kept when the registration ends, to fill the form in for
    /// registering again; empty while a free license's key is in the mail.
    @Published private(set) var licenseKey: String
    /// Whether the key this copy holds, or awaits, is a free license's, as
    /// the server said when it issued or checked it. Kept when the
    /// registration ends, as the key and the address are, so the window can
    /// say what the form holds. Absent from a registration an earlier build
    /// made, and read as false then: every key before the free license was
    /// bought, so an update never locks a paying user out of anything.
    @Published private(set) var isFree: Bool
    /// How many Macs the key registers at once, as the server last said for
    /// it. Nil until it has said: a registration an earlier build made keeps
    /// no count, and its first verify after the update brings one. The
    /// registration window words the key's rules by it (`explanation(macs:)`),
    /// and without a count it words them so they hold for any key.
    @Published private(set) var maxDevices: Int?
    /// How many Macs the key is registered on, this one included, as of the
    /// last register or verify: the window shows it as "Macs in use: 2 of 5"
    /// (`usage(macs:of:)`), and verifies as it opens so the number is
    /// current. Nil while the server has not said, and once this Mac is off
    /// the key.
    @Published private(set) var deviceCount: Int?
    /// The moment the first month of the free license this copy is
    /// registered to ends, as the server last said (`full_until`): the
    /// month that includes custom charge bounds and Keep Awake. Nil for a
    /// paid key, for a free license the server has named no moment for, and
    /// once this Mac is off the key. The copy goes by the day, not the
    /// minute (`fullEnd`), so the windows can name that day and be right
    /// about all of it.
    @Published private(set) var fullUntil: Date?
    /// What this copy's registration allows right now (LicenseTier). Stored,
    /// not read off the fields above, because one of its changes comes from
    /// the clock alone: a free license's first month running out. Decided in
    /// one place (`settleTier`), after every field of a change has landed,
    /// so nothing ever sees a tier that is half of one state and half of
    /// the next.
    @Published private(set) var tier: LicenseTier
    /// True from the moment the first month runs out on a copy that had it
    /// (the charge bounds went back to the defaults and Keep Awake locked)
    /// until the panel's note about it is dismissed
    /// (`dismissFullEndedNotice`), across restarts. Dropped when the copy
    /// leaves the plain free tier, since the note would no longer be true.
    @Published private(set) var fullEndedNotice: Bool
    @Published private(set) var isBusy = false
    @Published var lastError: String?

    /// How many times a registration has begun or ended on this copy: up by
    /// one at each register, deregister, and verify that ends it. A verify
    /// answer carries the count it was asked under and is applied only while
    /// that count stands (see applyVerification). Internal, not private, so
    /// tests can hand applyVerification a count of their own.
    private(set) var registrationGeneration = 0

    let deviceSerial: String?

    /// Where the state persists: the app's standard defaults, or a scratch
    /// suite in tests.
    private let defaults: UserDefaults
    /// The clock the first month is read against: the Mac's, or one a test
    /// sets.
    private let now: () -> Date
    /// Sets off the daily verify (see `startVerifying`).
    private var verifyClock: ClockTimer?
    /// Fires when the first month's last day is over (`settleTier`).
    private var fullEndTimer: Timer?
    /// What tells the copy that the time on this Mac is no longer what the
    /// timer was set by: a wake from sleep, a changed clock or time zone, a
    /// new day.
    private var clockObservers: [(NotificationCenter, NSObjectProtocol)] = []

    private static let emailDefaultsKey = "registration.email"
    private static let nameDefaultsKey = "registration.name"
    private static let keyDefaultsKey = "registration.licenseKey"
    private static let maxDevicesDefaultsKey = "registration.maxDevices"
    private static let deviceCountDefaultsKey = "registration.deviceCount"
    private static let activeDefaultsKey = "registration.active"
    private static let freeDefaultsKey = "registration.free"
    /// The moment the first month ends, in seconds since 1970.
    private static let fullUntilDefaultsKey = "registration.fullUntil"
    /// Whether the first month was running when the copy last looked, so a
    /// copy that was not running when the month ran out says so at its next
    /// launch, as one that was running does at that moment.
    private static let fullRunningDefaultsKey = "registration.fullRunning"
    private static let fullEndedNoticeDefaultsKey = "registration.fullEndedNotice"
    /// Where a free license is asked for: the server's trial door, which
    /// issues Ampere's free license (the product names it).
    private static let freeLicensePath = "/api/pub/license/trial"
    /// Where a paid license is bought.
    static let buyURL = URL(string: "https://amperebattery.app/#pricing")!
    /// Sent with every call, so the server only ever hands this app an
    /// Ampere key: another app's key answers "Invalid license key" instead
    /// of taking one of its own Macs' places for this one.
    private static let product = "ampere"
    /// Sent with the calls that can start a free license's first month or
    /// word the key's mail by it (register, verify, the free license
    /// request): this build reads the moment the month ends (`full_until`)
    /// and shows it. The server starts the month only for a build that says
    /// so, so that an earlier build, which would show nothing of the month,
    /// uses none of it up. Always true here, and a JSON boolean: the server
    /// refuses a word in its place.
    private static let readsFullUntil = true

    /// Bare app version ("0.0.48") reported with register/verify so the
    /// license dashboard can show what each Mac runs. Strips the git-tag
    /// "v" prefix, matching the updater's version comparison.
    private static let appVersion = AppVersion.current.hasPrefix("v")
        ? String(AppVersion.current.dropFirst())
        : AppVersion.current

    /// This Mac's macOS version ("26.7.1"), reported with register/verify
    /// beside the app version. It shows the license dashboard which systems
    /// registered Macs run, which is what decides the oldest macOS the app
    /// has to keep supporting. Only registered copies ever send it: an
    /// unregistered copy makes no license-server call at all.
    private static let macOSVersion = SystemVersion.current

    /// Production server; override for local testing with
    /// `defaults write <bundle id> registration.serverURL http://localhost:8080`.
    private var baseURL: URL {
        if let override = defaults.string(forKey: "registration.serverURL"),
           let url = URL(string: override) {
            return url
        }
        return URL(string: "https://azcode.dev")!
    }

    /// The defaults are the app's own, the serial this Mac's and the clock
    /// the Mac's; tests pass a scratch suite and a made-up serial, so nothing
    /// they do reaches the real preferences or names a real Mac, and a clock
    /// of their own where the first month is what they test.
    init(defaults: UserDefaults = .standard, deviceSerial: String? = deviceSerialNumber(),
         now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.deviceSerial = deviceSerial
        self.now = now
        self.email = defaults.string(forKey: Self.emailDefaultsKey) ?? ""
        self.name = defaults.string(forKey: Self.nameDefaultsKey) ?? ""
        self.licenseKey = defaults.string(forKey: Self.keyDefaultsKey) ?? ""
        // Absent for a copy registered before the count was kept: unknown,
        // not one, until the first verify brings the key's own count.
        self.maxDevices = (defaults.object(forKey: Self.maxDevicesDefaultsKey) as? Int).map { max(1, $0) }
        self.deviceCount = defaults.object(forKey: Self.deviceCountDefaultsKey) as? Int
        // Absent for a registration from before the free license: bought.
        let free = defaults.bool(forKey: Self.freeDefaultsKey)
        let registered = defaults.bool(forKey: Self.activeDefaultsKey)
        // Absent for a registration from before the first month, and for
        // every key but a free license's: no month.
        let until = (defaults.object(forKey: Self.fullUntilDefaultsKey) as? Double)
            .map { Date(timeIntervalSince1970: $0) }
        self.isFree = free
        self.isRegistered = registered
        self.fullUntil = until
        // The tier by the clock as the copy launches, which is the one the
        // monitor is built on (AppDelegate): a month that ran out while the
        // app was not running is over for this launch from its first line.
        let running = Self.fullRuns(registered: registered, free: free, until: until, now: now())
        let tier = Self.tier(registered: registered, free: free, full: running)
        self.tier = tier
        // That month ran out unseen: the note the copy would have raised at
        // that moment is raised now. One raised earlier and not dismissed
        // yet is still owed, as long as it is still true: a free license
        // past its first month, with the day to name.
        let ranOut = tier == .free && until != nil && defaults.bool(forKey: Self.fullRunningDefaultsKey)
        let owed = defaults.bool(forKey: Self.fullEndedNoticeDefaultsKey)
        let notice = tier == .free && until != nil && (ranOut || owed)
        self.fullEndedNotice = notice

        if ranOut {
            AmpereLog.app("Ampere: The free license's first month is over; custom charge bounds and Keep Awake are locked")
        }
        if notice != owed { defaults.set(notice, forKey: Self.fullEndedNoticeDefaultsKey) }
        rememberFullRunning(running)
        scheduleFullEnd()
        // The timer is set by the time as it was read just now. A wake from
        // sleep, a changed clock or time zone, and a new day are when that
        // may no longer be the time on this Mac.
        let centers: [(NotificationCenter, Notification.Name)] = [
            (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification),
            (.default, .NSSystemClockDidChange),
            (.default, .NSSystemTimeZoneDidChange),
            (.default, .NSCalendarDayChanged),
        ]
        clockObservers = centers.map { center, name in
            (center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.clockMoved()
            })
        }

        startVerifying()
    }

    deinit {
        fullEndTimer?.invalidate()
        for (center, observer) in clockObservers { center.removeObserver(observer) }
    }

    /// The tier a registration allows: none without one, everything with a
    /// bought key, and with a free license the default range alone once its
    /// first month is over (`full` says whether that month runs).
    static func tier(registered: Bool, free: Bool, full: Bool = false) -> LicenseTier {
        guard registered else { return .unlicensed }
        guard free else { return .paid }
        return full ? .freeFull : .free
    }

    /// The tier as it changes, for AppDelegate to mirror into the monitor:
    /// the current value first, then every change, each once.
    ///
    /// Delivered on the next turn of the main queue, never in the moment of
    /// the change. A published property emits before it changes, so a
    /// subscriber that runs there sees the registration's own properties
    /// still in their old state; and taking charge control, which the tier
    /// sets off, waits on helper processes on the main queue, which spins
    /// the main run loop, and a SwiftUI view that renders in that nested
    /// loop renders the old state and is not asked again. (Putting charge
    /// control back is only queued now, and a takeover after a license
    /// hold follows the SMC queue a turn later still: BatteryMonitor.
    /// refresh.) The registration window showed the form after a key had
    /// registered, and the registered state after Deregister, until the
    /// next click (the owner, 2026-10-16). By the next turn the change is
    /// complete and the window has drawn it.
    var tierPublisher: AnyPublisher<LicenseTier, Never> {
        $tier.removeDuplicates()
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    // MARK: - The first month

    /// The moment a free license's first month is over on this Mac: the
    /// start of the day after the one the server's moment falls on here.
    /// Going by the day gives every Mac the whole of the day the windows
    /// name, whatever its time zone, and never less than the month the
    /// server counted.
    static func fullEnd(for until: Date, calendar: Calendar = .autoupdatingCurrent) -> Date {
        let day = calendar.startOfDay(for: until)
        return calendar.date(byAdding: .day, value: 1, to: day) ?? until
    }

    /// Whether the first month runs at `now`: only for a Mac registered to
    /// a free license the server has named the month's end for, and through
    /// the end of that day.
    static func fullRuns(registered: Bool, free: Bool, until: Date?, now: Date,
                         calendar: Calendar = .autoupdatingCurrent) -> Bool {
        guard registered, free, let until else { return false }
        return now < fullEnd(for: until, calendar: calendar)
    }

    /// How many days the first month still has at `now`, today counted: 1 on
    /// its last day.
    static func fullDaysLeft(until: Date, now: Date, calendar: Calendar = .autoupdatingCurrent) -> Int {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                           to: fullEnd(for: until, calendar: calendar)).day ?? 1
        return max(1, days)
    }

    /// True while this copy's free license includes custom charge bounds
    /// and Keep Awake.
    var fullRunning: Bool { tier == .freeFull }

    /// How many days the first month still has, today counted; nil when it
    /// is not running.
    var fullDaysLeft: Int? {
        guard fullRunning, let fullUntil else { return nil }
        return Self.fullDaysLeft(until: fullUntil, now: now())
    }

    /// The OK of the panel's note that the first month is over.
    func dismissFullEndedNotice() {
        setFullEndedNotice(false)
    }

    /// Decides the tier from the registration as it stands and the clock,
    /// and sets the timer for the moment the clock alone will change it:
    /// the end of the first month's last day. Called once every field of a
    /// change has landed (setState), and whenever the time on this Mac may
    /// have moved past that moment or back before it (the timer, a wake, a
    /// changed clock or time zone, a new day, the registration window
    /// opening). The server is not asked: the copy holds the moment, so
    /// the month ends on time on a Mac that is offline too.
    ///
    /// The month running out on a copy that stays on its free license
    /// raises the panel's note (`fullEndedNotice`): the monitor puts the
    /// charge bounds back to the defaults and ends a Keep Awake session off
    /// the tier (AppDelegate's sink), and the note is what says why. Any way
    /// off the plain free tier drops the note: the month runs again (the
    /// server named a later day), the key is a paid one now, or the
    /// registration ended. So does losing the day the note names.
    func settleTier() {
        let running = Self.fullRuns(registered: isRegistered, free: isFree, until: fullUntil, now: now())
        let settled = Self.tier(registered: isRegistered, free: isFree, full: running)
        if settled != tier {
            if tier == .freeFull, settled == .free, fullUntil != nil {
                AmpereLog.app("Ampere: The free license's first month is over; custom charge bounds and Keep Awake are locked")
                setFullEndedNotice(true)
            } else if settled != .free {
                setFullEndedNotice(false)
            }
            tier = settled
        }
        // The note names the month's last day: with no day known (the
        // server now holds this Mac under another key), there is none.
        if fullUntil == nil { setFullEndedNotice(false) }
        rememberFullRunning(running)
        scheduleFullEnd()
    }

    /// The time on this Mac is not what the timer was set by. The windows'
    /// count of the days left is read off the clock as they draw, so while
    /// the month runs they are told to draw again, and the tier is settled
    /// by the time as it is now.
    private func clockMoved() {
        if fullRunning { objectWillChange.send() }
        settleTier()
    }

    private func setFullEndedNotice(_ raised: Bool) {
        guard raised != fullEndedNotice else { return }
        fullEndedNotice = raised
        defaults.set(raised, forKey: Self.fullEndedNoticeDefaultsKey)
    }

    /// Written only when it changes, so a copy that never had a first month
    /// keeps no word of one.
    private func rememberFullRunning(_ running: Bool) {
        guard defaults.bool(forKey: Self.fullRunningDefaultsKey) != running else { return }
        defaults.set(running, forKey: Self.fullRunningDefaultsKey)
    }

    /// One timer, for the end of the first month's last day, while the month
    /// runs. It only ever asks for the tier to be settled again, so one that
    /// fires early (the clock was set back since) sets itself anew.
    private func scheduleFullEnd() {
        fullEndTimer?.invalidate()
        fullEndTimer = nil
        guard fullRunning, let fullUntil else { return }
        let wait = max(1, Self.fullEnd(for: fullUntil).timeIntervalSince(now()))
        fullEndTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            self?.settleTier()
        }
    }

    // MARK: - Actions

    func register(email rawEmail: String, key rawKey: String, completion: @escaping (Bool) -> Void) {
        let email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !email.isEmpty, email.contains("@"), !key.isEmpty else {
            lastError = "Enter a valid email and registration key"
            completion(false)
            return
        }
        guard let serial = deviceSerial else {
            lastError = "Could not identify this Mac"
            completion(false)
            return
        }

        isBusy = true
        lastError = nil
        post("/api/pub/license/register",
             body: ["email": email, "license_key": key, "device_serial": serial, "product": Self.product,
                    "app_version": Self.appVersion, "macos_version": Self.macOSVersion,
                    "reads_full_until": Self.readsFullUntil]) { [weak self] result in
            guard let self else { return }
            self.isBusy = false
            switch result {
            case .success(let json):
                // The key as the server spells it, which is how the window
                // shows it; the typed one where the answer names none. The
                // first month's end is a free license's alone, and the
                // answer's or none: a registration carries nothing over
                // from the key before.
                let facts = LicenseFacts(license: json)
                self.setState(registered: true, email: email, key: facts.key ?? key,
                              name: facts.name ?? "", maxDevices: facts.maxDevices,
                              deviceCount: .some(facts.deviceCount), free: facts.isFree,
                              fullUntil: .some(facts.isFree ? facts.fullUntil : nil))
                AmpereLog.app("Ampere: Registered to %@ (a %@ key for %d Macs)", email,
                              facts.isFree ? "free license" : "paid", facts.maxDevices)
                completion(true)
            case .failure(let message, _):
                self.lastError = message
                completion(false)
            }
        }
    }

    /// Asks the server for a free license: a key issued to `name` and
    /// `email`, holding one Mac, never ending, which the server mails to the
    /// address and never hands back here. The key is then entered under
    /// Registration Key, with the address, and registered through
    /// `register`, which is what proves the address is the asker's. On a
    /// yes the copy knows the address and the holder's name, holds no key,
    /// and the window says where the key went (`pendingFreeKeyMessage`);
    /// otherwise `lastError` says why not, in the server's words when it
    /// refused (a free license already issued to the address or to this
    /// Mac, a mail that could not go, one mailed moments ago). Asked again
    /// for the same address from this Mac, the server mails the key again.
    func requestFreeLicense(name rawName: String, email rawEmail: String, completion: @escaping (Bool) -> Void) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty, !email.isEmpty, email.contains("@") else {
            lastError = "Enter your name and the email address the free license should be issued to"
            completion(false)
            return
        }
        guard let serial = deviceSerial else {
            lastError = "Could not identify this Mac"
            completion(false)
            return
        }

        isBusy = true
        lastError = nil
        // The app's version tells the server this build takes the key from
        // its mailbox, the way DBClient's builds since 0.3.0 do; that it
        // reads the first month's end lets the key's mail say the month
        // starts when the key is registered.
        post(Self.freeLicensePath,
             body: ["name": name, "email": email, "device_serial": serial, "product": Self.product,
                    "app_version": Self.appVersion,
                    "reads_full_until": Self.readsFullUntil]) { [weak self] result in
            guard let self else { return }
            self.isBusy = false
            switch result {
            case .success(let json):
                // The key is in the mail, not in the answer: whatever key
                // the copy held makes way for it, and so does that key's
                // first month.
                let facts = LicenseFacts(license: json)
                self.setState(registered: false, email: email, key: "",
                              name: facts.name ?? name, deviceCount: .some(nil), free: true,
                              fullUntil: .some(nil))
                AmpereLog.app("Ampere: Free license key mailed to %@", email)
                completion(true)
            case .failure(let message, _):
                self.lastError = message
                completion(false)
            }
        }
    }

    func deregister(completion: @escaping (Bool) -> Void) {
        guard let serial = deviceSerial else {
            lastError = "Could not identify this Mac"
            completion(false)
            return
        }
        isBusy = true
        lastError = nil
        post("/api/pub/license/deregister",
             body: ["email": email, "device_serial": serial, "product": Self.product]) { [weak self] result in
            guard let self else { return }
            self.isBusy = false
            switch result {
            case .success:
                self.setState(registered: false, deviceCount: .some(nil), fullUntil: .some(nil))
                AmpereLog.app("Ampere: Deregistered")
                completion(true)
            case .failure(_, let status) where status == 404:
                // The server has no active registration for this Mac — the
                // goal state is already true, so agree with it locally.
                self.setState(registered: false, deviceCount: .some(nil), fullUntil: .some(nil))
                completion(true)
            case .failure(let message, _):
                self.lastError = message
                completion(false)
            }
        }
    }

    /// Ask the server whether this email + serial still hold a valid
    /// registration: about once a day, and each time the registration window
    /// opens. Only a definitive `valid: false` clears local state; errors and
    /// network failures leave it untouched.
    func verify() {
        guard isRegistered, !email.isEmpty, let serial = deviceSerial else { return }
        let asked = registrationGeneration
        post("/api/pub/license/verify",
             body: ["email": email, "device_serial": serial, "product": Self.product,
                    "app_version": Self.appVersion, "macos_version": Self.macOSVersion,
                    "reads_full_until": Self.readsFullUntil]) { [weak self] result in
            guard let self, case .success(let json) = result else { return }
            self.applyVerification(json, askedUnder: asked)
        }
    }

    /// A verify answer, applied only while the registration it was asked
    /// about still stands: the one in force when it was sent, told by the
    /// generation count. An answer that lands after this copy deregistered
    /// (Deregister clicked while the window's own check was still on the
    /// wire) speaks of a registration this copy no longer holds, and changes
    /// nothing: without this, a late "valid" would mark a deregistered copy
    /// registered again. The count, not the email, is what identifies the
    /// registration, so an answer to the old one cannot act on a new one
    /// made to the same email either: a late "not valid", from a server that
    /// answered after the deregistration it was racing, would otherwise end
    /// the new registration, report a lapse, and reset the charge bounds.
    func applyVerification(_ json: [String: Any], askedUnder generation: Int) {
        guard isRegistered, generation == registrationGeneration,
              let valid = json["valid"] as? Bool else { return }
        if !valid {
            AmpereLog.app("Ampere: Registration no longer valid, switching to unregistered")
            setState(registered: false, deviceCount: .some(nil), fullUntil: .some(nil))
            lastError = isFree ? Self.freeLapsedMessage : Self.lapsedMessage
        } else if let license = json["license"] as? [String: Any] {
            // Keep the key, the licensee name, the key's Macs and the key's
            // kind in sync with the server: the name can be filled in or
            // corrected after the initial registration, an admin can give
            // the key room for more Macs (or fewer), other Macs join and
            // leave it, and a registration from before the free license
            // learns here that its key is a bought one (which it was read
            // as all along). The key is the one that holds this Mac, which
            // the window shows: where this Mac is on two keys of the
            // address, the server answers for the later registration, and
            // every fact here is that key's.
            let facts = LicenseFacts(license: license)
            let key = facts.key.flatMap { $0 == licenseKey ? nil : $0 }
            // The name and the Macs in use are the two facts an answer may
            // leave out. Left out of an answer about the key held, they
            // stay as they are. Left out of an answer that names another
            // key, they are not known: the held key's must not stand in
            // for them. AMP-NEW came up as Ada's, in use on "4 of 2" Macs,
            // from the name and the count kept for AMP-OLD, and was kept
            // that way for the next launch (the review of 2026-12-25). So
            // the facts of another key are replaced together, as a
            // registration's answer sets them (register).
            let anotherKey = facts.key.map { !Self.sameKey($0, licenseKey) } ?? false
            let named = facts.name ?? (anotherKey ? "" : self.name)
            let counted = facts.deviceCount ?? (anotherKey ? nil : self.deviceCount)
            let name = named == self.name ? nil : named
            let deviceCount: Int?? = counted == self.deviceCount ? nil : .some(counted)
            let maxDevices = facts.maxDevices == self.maxDevices ? nil : facts.maxDevices
            let free = facts.isFree == isFree ? nil : facts.isFree
            // The first month's end goes the same way. It is a free
            // license's alone, so a paid key has none. An answer that names
            // a moment sets it: the month has started (an existing free
            // license starts it with this build's first check), or staff
            // moved its end. One that leaves it out of an answer about the
            // key held keeps the moment the copy has, so a server that
            // could not read it just then ends nobody's month; left out of
            // an answer about another key, it is not known.
            let ends = facts.isFree ? facts.fullUntil ?? (anotherKey ? nil : self.fullUntil) : nil
            let fullUntil: Date?? = ends == self.fullUntil ? nil : .some(ends)
            if key != nil || name != nil || maxDevices != nil || deviceCount != nil || free != nil
                || fullUntil != nil {
                setState(registered: true, key: key, name: name, maxDevices: maxDevices,
                         deviceCount: deviceCount, free: free, fullUntil: fullUntil)
            }
        }
    }

    /// Whether two spellings name one key. The server reads a key without
    /// regard to how it was typed (it puts every key it is given in
    /// capitals, as `register` does before sending one), so a key that
    /// comes back in another case is the key held, in the server's
    /// spelling, and its facts are still its own.
    static func sameKey(_ one: String, _ other: String) -> Bool {
        one.uppercased() == other.uppercased()
    }

    /// Called as the registration window opens. A stale form error from an
    /// earlier attempt goes, but why a daily verify ended the registration
    /// stays: the window is usually closed when a verify ends it, and opening
    /// it is where the user looks; the next register attempt clears it. A
    /// registered copy then asks the server for the registration as it
    /// stands, so the Macs in use are current the moment the window shows
    /// (DBClient's License pane does the same). An unregistered copy asks
    /// nothing. The window also says how a free license's first month
    /// stands, so the tier is settled by the clock first.
    func windowOpened() {
        if lastError != Self.lapsedMessage, lastError != Self.freeLapsedMessage { lastError = nil }
        settleTier()
        verify()
    }

    // MARK: - Words

    /// What the registration window says when a daily verify ends the
    /// registration: every way a key can stop holding this Mac.
    static let lapsedMessage = "The registration is no longer valid for this Mac: this Mac was deregistered or released from the key, another Mac took its place, the license ended, or it was withdrawn."

    /// The same for a free license, which has no end to run out: this Mac
    /// came off the key, or the key was withdrawn.
    static let freeLapsedMessage = "The free license is no longer valid for this Mac: this Mac was deregistered or released from the key, another Mac took its place, or the key was withdrawn. Press Register to put this Mac back on it, or register a paid key."

    /// What the window says of a copy that asked for a free license and
    /// holds no key yet: where the key went, and what to do with it.
    static func pendingFreeKeyMessage(email: String) -> String {
        "A free license key was emailed to \(email). Enter it under Registration Key, with that email address, and press Register. No email? Check the spam folder, or press Get Free License again to have it sent again."
    }

    /// What the window says of a copy that holds a free license's key but
    /// is not registered to it (Deregister This Mac, or a lapse): Register
    /// puts this Mac back on.
    static let freeKeyHeldMessage = "This Mac is off its free license. Press Register to put it back on, or register a paid key with the email it was issued to."

    /// What the window says above the form of an unregistered copy: what a
    /// license is for and how the free one is had.
    static let unregisteredExplanation = "Ampere needs a license to run, and the free one takes your name and email address: press Get Free License and the key is emailed to you; enter it under Registration Key, with the same address, and press Register. One free license per email address and per Mac, never expiring."

    /// The paragraph beneath it: what the free license gives, the first
    /// month and then for good, and what needs a paid one. It speaks of the
    /// license's first month and not of "your" month: the form is also what
    /// a copy shows whose free license is past its first month.
    static let unregisteredMonthExplanation = "For its first month, the free license includes custom charge bounds and Keep Awake. After that it keeps running in the default 40 to 60% charge range, and those two need a paid license."

    /// The registered window's account of a free license outside its first
    /// month: what it gives, what a paid key adds, and how to move to one on
    /// this Mac.
    static let freeExplanation = "A free license runs Ampere in the default 40 to 60% charge range and registers one Mac at a time. Custom charge bounds and Keep Awake need a paid license: buy one at amperebattery.app, press Deregister This Mac here, then register the paid key with the email it was issued to."

    // The first month's words. Each names the two features, never "full
    // features" or "everything", and each that names the day says what
    // happens after it and that the free license itself goes on: nothing
    // here may read as the license ending, or leave the bounds going back
    // to the defaults as a surprise (the owner's ask, 2026-12-31).

    /// A day as the windows name it, on this Mac's calendar: "January 31,
    /// 2027" in the registration window, "January 31" on the panel and
    /// wherever the year has just been said.
    static func day(_ date: Date, year: Bool) -> String {
        year ? date.formatted(.dateTime.month(.wide).day().year())
             : date.formatted(.dateTime.month(.wide).day())
    }

    /// How long the first month still runs, as a count of its days with
    /// today among them: "31 days left", and "last day" for the one that
    /// "1 day left" would leave unclear.
    static func fullDaysLeftWords(_ days: Int) -> String {
        days <= 1 ? "last day" : "\(days) days left"
    }

    /// The registered window's line for a free license inside its first
    /// month: what is included, and through which day.
    static func fullRunningLine(until: Date, daysLeft: Int) -> String {
        "Custom charge bounds and Keep Awake are included through \(day(until, year: true)) (\(fullDaysLeftWords(daysLeft)))."
    }

    /// The same window's account of what comes after that day, in place of
    /// `freeExplanation` while the month runs: what changes, what does not,
    /// and how to keep the two.
    static func fullRunningExplanation(until: Date) -> String {
        "After \(day(until, year: false)), the charge bounds return to the default 40 to 60% and Keep Awake is locked. Your free license keeps running and never expires. To keep both, buy a paid license at amperebattery.app, press Deregister This Mac here, then register the paid key with the email it was issued to."
    }

    /// The registered window's line once the first month is over.
    static func fullEndedLine(until: Date) -> String {
        "Custom charge bounds and Keep Awake were included through \(day(until, year: true))."
    }

    /// The registered window's line for how many Macs the key is registered
    /// on, out of the Macs it registers: "Macs in use: 2 of 5". Nil, and no
    /// line, while either number is unknown, and for a one-Mac key, which is
    /// only ever in use on this Mac.
    static func usage(macs count: Int?, of room: Int?) -> String? {
        guard let count, let room, room > 1 else { return nil }
        return "Macs in use: \(count) of \(room)"
    }

    /// The registered window's account of the key's rules, for the key this
    /// copy holds: how many Macs it registers and how room is made on it. A
    /// one-Mac key moves to whichever Mac registers it; a key with room for
    /// several holds them, and refuses a further Mac once full. Before the
    /// server has said (nil), only what holds for every key.
    static func explanation(macs count: Int?) -> String {
        guard let count else {
            return "Deregister This Mac takes this Mac off the key, so another Mac can register with it."
        }
        return count <= 1
            ? "This key registers one Mac at a time. To move it, deregister here, or simply register on the other Mac with the same email and key: the key moves there, and this Mac goes back to unregistered at its next check."
            : "This key registers up to \(count) Macs at once. Deregister This Mac takes this Mac off the key, and a Mac that is gone can be released under My Licenses at azcode.dev. When the key is full, another Mac is refused until you make room."
    }

    // MARK: - Internals

    /// Verify `first` seconds from now, shortly after launch, and from then
    /// on about once a day, with jitter (same rationale as the update
    /// check: avoid coordinated client stampedes). The day is one on the
    /// Mac's clock (`ClockTimer`): a timer alone counts only the time the
    /// Mac is awake, which made the daily verify come round every few days
    /// on a Mac that sleeps a lot.
    /// Internal (not private), and the two times are parameters, so a test
    /// can run the schedule in moments.
    func startVerifying(firstAfter first: TimeInterval = 15, wakeDelay: TimeInterval = ClockTimer.wakeDelay) {
        let clock = ClockTimer(wakeDelay: wakeDelay, now: now) { [weak self] in
            guard let self else { return }
            self.verify()
            self.verifyClock?.schedule(after: Double.random(in: Self.verifyInterval))
        }
        verifyClock = clock
        clock.schedule(after: first)
    }

    /// How long until the next daily verify, as the range it is picked from.
    /// Internal (not private) so the range can be pinned by tests.
    static let verifyInterval: Range<TimeInterval> = 79200 ..< 93600

    /// When the next daily verify is due.
    var verifyDue: Date? { verifyClock?.due }

    /// Persist and publish a registration state change. Nil leaves a field as
    /// it is. Email/name/key are kept on deregistration so the form can
    /// prefill for a later re-register; the key's room for Macs is kept too,
    /// and replaced by the server's own at the next registration. The Macs
    /// in use describe the key only while this Mac is on it, so leaving
    /// clears them: `deviceCount` is doubly optional because "none known"
    /// is itself an answer (.some(nil) clears it). The first month's end is
    /// the key's in the same way, and doubly optional for the same reason.
    /// The tier is settled last, once every field has landed (`settleTier`).
    private func setState(registered: Bool, email: String? = nil, key: String? = nil,
                          name: String? = nil, maxDevices: Int? = nil, deviceCount: Int?? = nil,
                          free: Bool? = nil, fullUntil: Date?? = nil) {
        // A registration begins or ends: the register call and the free
        // license request (the two that give the email) and every change
        // of the active flag. A verify that only refreshes the key's
        // facts, the key the server names among them, leaves the count
        // alone, so two checks in flight at once cannot discard each
        // other's answer.
        if registered != isRegistered || email != nil { registrationGeneration &+= 1 }
        if let email { self.email = email; defaults.set(email, forKey: Self.emailDefaultsKey) }
        if let name { self.name = name; defaults.set(name, forKey: Self.nameDefaultsKey) }
        if let key { self.licenseKey = key; defaults.set(key, forKey: Self.keyDefaultsKey) }
        if let free { self.isFree = free; defaults.set(free, forKey: Self.freeDefaultsKey) }
        if let fullUntil {
            self.fullUntil = fullUntil
            if let fullUntil {
                defaults.set(fullUntil.timeIntervalSince1970, forKey: Self.fullUntilDefaultsKey)
            } else {
                defaults.removeObject(forKey: Self.fullUntilDefaultsKey)
            }
        }
        if let maxDevices {
            self.maxDevices = max(1, maxDevices)
            defaults.set(self.maxDevices, forKey: Self.maxDevicesDefaultsKey)
        }
        if let deviceCount {
            self.deviceCount = deviceCount
            if let deviceCount {
                defaults.set(deviceCount, forKey: Self.deviceCountDefaultsKey)
            } else {
                defaults.removeObject(forKey: Self.deviceCountDefaultsKey)
            }
        }
        isRegistered = registered
        defaults.set(registered, forKey: Self.activeDefaultsKey)
        settleTier()
    }

    private enum PostResult {
        case success([String: Any])
        case failure(String, Int)

        static func failure(_ message: String) -> PostResult { .failure(message, 0) }
    }

    /// POST JSON to the license server and deliver the parsed response on the
    /// main queue. Non-2xx responses surface the server's message (the API
    /// returns a bare JSON string on errors).
    private func post(_ path: String, body: [String: Any],
                      completion: @escaping (PostResult) -> Void) {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 15

        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            let result: PostResult
            if let error {
                result = .failure(error.localizedDescription)
            } else if let http = response as? HTTPURLResponse {
                // .fragmentsAllowed: the API returns bare JSON strings for
                // error messages, which are fragments at the top level.
                let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
                if (200 ..< 300).contains(http.statusCode) {
                    result = .success(json as? [String: Any] ?? [:])
                } else {
                    let message = json as? String ?? "Server error (\(http.statusCode))"
                    result = .failure(message, http.statusCode)
                }
            } else {
                result = .failure("No response from server")
            }
            DispatchQueue.main.async { completion(result) }
        }
        task.resume()
    }
}
