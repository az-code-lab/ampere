import XCTest
import Combine
import SwiftUI
@testable import Ampere

/// The registration client against a license server of the test's own. A
/// URLProtocol stub answers every call to license.test, an address that
/// exists nowhere, so a call the stub missed fails instead of reaching the
/// real server; a scratch defaults suite stands in for the app's preferences,
/// and the serial is made up. Pinned here: how many Macs the key registers,
/// and how many it is in use on, are read from the server's answers and
/// survive a relaunch; the window's words follow them, and opening the window
/// checks the registration so the Macs in use are current; a verify answer
/// that lands after this copy deregistered changes nothing, even once it has
/// registered again to the same email; a full key's
/// refusal reaches the user in the server's words; a registration a verify
/// ended keeps saying why until the next attempt; register names the
/// product so another app's key is never bound; the key the registered
/// window shows is the one the server holds this Mac under, with that key's
/// own facts and never those of the key before it; and a free license's
/// first month: the copy tells the server it reads the month's end, keeps
/// the moment the answers carry, has custom charge bounds and Keep Awake
/// through the end of that day on this Mac, and moves to the plain free tier
/// by itself when the day is over, with a note that says so, running or not.
final class RegistrationTests: XCTestCase {

    private static let serial = "C02TEST12345"
    private var folder: URL!
    private var defaults: UserDefaults!

    /// The test's preferences live in a folder of their own under the
    /// temporary directory, removed after the test. A suite named by a path
    /// keeps its file at that path; a plain suite name would land in
    /// ~/Library/Preferences, where the preferences daemon writes an emptied
    /// domain back after `removePersistentDomain`, so every run would leave
    /// files there for good (DBClient's ScratchPreferences, which this
    /// follows, found 3,000 of them).
    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ampere-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: folder.appendingPathComponent("registration").path)
        defaults.set("https://license.test", forKey: "registration.serverURL")
        LicenseServerStub.reset()
        URLProtocol.registerClass(LicenseServerStub.self)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(LicenseServerStub.self)
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: Reading the server's answers

    func testLicenseFacts_ReadTheKeysMacCounts() throws {
        XCTAssertEqual(try facts(#"{"license_key":"AMP-A","product":"ampere","email":"ada@example.com","name":"Ada","max_devices":5,"device_count":2}"#),
                       LicenseFacts(key: "AMP-A", name: "Ada", maxDevices: 5, deviceCount: 2))
        XCTAssertEqual(try facts(#"{"name":"Ada","max_devices":1}"#).maxDevices, 1)
        // A server that says nothing, or nonsense, means one: the way the
        // server itself reads an unsaid count.
        for unsaid in [#"{"name":"Ada"}"#, #"{"max_devices":0}"#, #"{"max_devices":-2}"#, #"{"max_devices":"5"}"#, #"{"max_devices":null}"#] {
            XCTAssertEqual(try facts(unsaid).maxDevices, 1, unsaid)
        }
        XCTAssertNil(try facts(#"{"max_devices":5}"#).name)
        // How many Macs the key is in use on is never guessed: a server that
        // does not say (one from before the count was sent), or says
        // nonsense, leaves it unknown.
        for unsaid in [#"{"max_devices":5}"#, #"{"device_count":0}"#, #"{"device_count":-1}"#, #"{"device_count":"2"}"#, #"{"device_count":null}"#] {
            XCTAssertNil(try facts(unsaid).deviceCount, unsaid)
        }
    }

    // MARK: The window's words

    func testExplanation_FollowsTheKeysRoom() {
        let one = RegistrationManager.explanation(macs: 1)
        XCTAssertTrue(one.contains("one Mac at a time"), one)
        XCTAssertTrue(one.contains("the key moves there"), one)
        XCTAssertFalse(one.contains("My Licenses"), one)

        let five = RegistrationManager.explanation(macs: 5)
        XCTAssertTrue(five.contains("up to 5 Macs at once"), five)
        XCTAssertTrue(five.contains("refused until you make room"), five)
        XCTAssertTrue(five.contains("My Licenses at azcode.dev"), five)
        XCTAssertFalse(five.contains("moves there"), five)

        // No count yet: only what holds for every key, neither kind's rules.
        let unknown = RegistrationManager.explanation(macs: nil)
        XCTAssertTrue(unknown.contains("takes this Mac off the key"), unknown)
        for claim in ["one Mac", "Macs at once", "moves there", "refused"] {
            XCTAssertFalse(unknown.contains(claim), unknown)
        }
    }

    func testUsage_SaysTheMacsInUseOutOfTheKeysRoom() {
        XCTAssertEqual(RegistrationManager.usage(macs: 2, of: 5), "Macs in use: 2 of 5")
        XCTAssertEqual(RegistrationManager.usage(macs: 5, of: 5), "Macs in use: 5 of 5")
        XCTAssertNil(RegistrationManager.usage(macs: 1, of: 1), "a one-Mac key is only ever in use on this Mac")
        XCTAssertNil(RegistrationManager.usage(macs: nil, of: 5), "no line while the server has not said")
        XCTAssertNil(RegistrationManager.usage(macs: 2, of: nil))
    }

    /// Existing users: a registration made by a build that kept no count
    /// stays registered through the update, says nothing about Macs until
    /// the server has said, and then keeps the key's own count.
    func testARegistrationFromAnEarlierBuild_WaitsForTheServersCount() {
        defaults.set(true, forKey: "registration.active")
        defaults.set("ada@example.com", forKey: "registration.email")
        defaults.set("Ada Lovelace", forKey: "registration.name")
        defaults.set("AMP-AAAAA-BBBBB", forKey: "registration.licenseKey")
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        XCTAssertTrue(registration.isRegistered)
        XCTAssertEqual(registration.email, "ada@example.com")
        XCTAssertEqual(registration.licenseKey, "AMP-AAAAA-BBBBB")
        XCTAssertNil(registration.maxDevices, "an earlier build kept no count, and none is guessed")

        LicenseServerStub.answer = { _ in (200, #"{"valid":true,"license":{"product":"ampere","email":"ada@example.com","name":"Ada Lovelace","max_devices":5}}"#) }
        registration.verify()
        waitUntil(registration.maxDevices != nil)
        XCTAssertEqual(registration.maxDevices, 5)
        XCTAssertTrue(registration.isRegistered)
        XCTAssertEqual(registration.name, "Ada Lovelace")
        XCTAssertEqual(RegistrationManager(defaults: defaults, deviceSerial: Self.serial).maxDevices, 5)
    }

    // MARK: Register and verify

    func testRegister_KeepsTheKeysMacCount_AcrossARelaunch() {
        LicenseServerStub.answer = { _ in
            (200, #"{"license_key":"AMP-AAAAA-BBBBB","product":"ampere","email":"ada@example.com","name":"Ada Lovelace","device_serial":"C02TEST12345","max_devices":5,"device_count":2,"status":"active"}"#)
        }
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        XCTAssertNil(registration.maxDevices, "a copy the server has said nothing to knows no count")
        XCTAssertNil(registration.deviceCount)

        XCTAssertTrue(register(registration, email: "  Ada@Example.com ", key: " amp-aaaaa-bbbbb "))
        XCTAssertTrue(registration.isRegistered)
        XCTAssertNil(registration.lastError)
        XCTAssertEqual(registration.name, "Ada Lovelace")
        XCTAssertEqual(registration.maxDevices, 5, "the key's room, as the server said it")
        XCTAssertEqual(registration.deviceCount, 2, "the Macs in use, this one included, as the server counted them")

        // What the server was sent: the pair, this Mac, and the app the key
        // must be for, so another app's key answers "Invalid license key".
        let call = LicenseServerStub.calls.last
        XCTAssertEqual(call?.path, "/api/pub/license/register")
        XCTAssertEqual(call?.body["email"] as? String, "ada@example.com")
        XCTAssertEqual(call?.body["license_key"] as? String, "AMP-AAAAA-BBBBB")
        XCTAssertEqual(call?.body["device_serial"] as? String, Self.serial)
        XCTAssertEqual(call?.body["product"] as? String, "ampere")

        // A relaunch restores the count with the rest of the registration,
        // before any verify has run.
        let relaunched = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        XCTAssertTrue(relaunched.isRegistered)
        XCTAssertEqual(relaunched.maxDevices, 5)
        XCTAssertEqual(relaunched.deviceCount, 2)
        XCTAssertEqual(relaunched.name, "Ada Lovelace")
    }

    func testRegister_AFullKeysRefusalIsShownInTheServersWords() {
        let full = "This license key is already registered on 5 Macs, all it allows. Deregister one of them in the app, or release one under My Licenses at azcode.dev, and try again."
        LicenseServerStub.answer = { _ in (403, "\"\(full)\"") }
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)

        XCTAssertFalse(register(registration, email: "ada@example.com", key: "AMP-A"))
        XCTAssertFalse(registration.isRegistered)
        XCTAssertEqual(registration.lastError, full)
        XCTAssertFalse(RegistrationManager(defaults: defaults, deviceSerial: Self.serial).isRegistered,
                       "a refusal leaves nothing registered for the next launch")
    }

    func testVerify_FollowsTheServersCounts_AndALapseSaysWhy() {
        LicenseServerStub.answer = { _ in (200, #"{"product":"ampere","email":"ada@example.com","name":"Ada","max_devices":1,"device_count":1}"#) }
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        XCTAssertTrue(register(registration, email: "ada@example.com", key: "AMP-A"))
        XCTAssertEqual(registration.maxDevices, 1)
        XCTAssertEqual(registration.deviceCount, 1)

        // An admin gave the key room for more Macs and renamed it, and two
        // more Macs joined: the next check brings all of it, and a relaunch
        // keeps it.
        LicenseServerStub.answer = { _ in (200, #"{"valid":true,"license":{"product":"ampere","email":"ada@example.com","name":"Ada King","max_devices":5,"device_count":3}}"#) }
        registration.verify()
        waitUntil(registration.maxDevices == 5)
        XCTAssertEqual(registration.maxDevices, 5)
        XCTAssertEqual(registration.deviceCount, 3)
        XCTAssertEqual(registration.name, "Ada King")
        XCTAssertTrue(registration.isRegistered)
        let call = LicenseServerStub.calls.last
        XCTAssertEqual(call?.path, "/api/pub/license/verify")
        XCTAssertNil(call?.body["license_key"], "the key itself is never sent again")
        XCTAssertEqual(call?.body["product"] as? String, "ampere")
        let relaunched = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        XCTAssertEqual(relaunched.maxDevices, 5)
        XCTAssertEqual(relaunched.deviceCount, 3)

        // This Mac was released from the key (or the license ended): the
        // copy goes back to unregistered, says every way that happens, and
        // keeps no count of Macs it is no longer one of.
        LicenseServerStub.answer = { _ in (200, #"{"valid":false}"#) }
        registration.verify()
        waitUntil(!registration.isRegistered)
        XCTAssertFalse(registration.isRegistered)
        XCTAssertNil(registration.deviceCount)
        XCTAssertEqual(registration.lastError, RegistrationManager.lapsedMessage)
        XCTAssertTrue(RegistrationManager.lapsedMessage.contains("released"))
        XCTAssertTrue(RegistrationManager.lapsedMessage.contains("another Mac took its place"))
        XCTAssertFalse(RegistrationManager(defaults: defaults, deviceSerial: Self.serial).isRegistered)
        XCTAssertNil(RegistrationManager(defaults: defaults, deviceSerial: Self.serial).deviceCount)

        // The window opening later still says why, and an unregistered copy
        // asks the server nothing; the next attempt clears the reason.
        let asked = LicenseServerStub.calls.count
        registration.windowOpened()
        XCTAssertEqual(registration.lastError, RegistrationManager.lapsedMessage)
        XCTAssertEqual(LicenseServerStub.calls.count, asked, "an unregistered copy never contacts the license server")
        LicenseServerStub.answer = { _ in (200, #"{"product":"ampere","email":"ada@example.com","name":"Ada","max_devices":5,"device_count":2}"#) }
        XCTAssertTrue(register(registration, email: "ada@example.com", key: "AMP-A"))
        XCTAssertNil(registration.lastError)
        XCTAssertEqual(registration.maxDevices, 5)
        XCTAssertEqual(registration.deviceCount, 2)
    }

    /// The verify nobody asks for: shortly after launch, then about once a
    /// day. The day is one on the Mac's clock. It used to be a day of the
    /// Mac being awake (see `ClockTimer`), so on a Mac that sleeps a lot the
    /// check came round every few days: a key moved to another Mac kept
    /// working here that much longer, and the version the license page
    /// shows for this Mac was that much older.
    func testTheDailyVerify_RunsAfterLaunch_ThenAboutOnceADayByTheClock() throws {
        XCTAssertEqual(RegistrationManager.verifyInterval, 22 * 3600 ..< 26 * 3600)
        // Every copy sets its first verify at launch, 15 seconds out.
        let launch = Date()
        let launched = RegistrationManager(defaults: try scratchDefaults("launched"), deviceSerial: Self.serial,
                                           now: { launch })
        XCTAssertEqual(launched.verifyDue, launch.addingTimeInterval(15))

        LicenseServerStub.answer = { _ in (200, #"{"product":"ampere","email":"ada@example.com","name":"Ada","max_devices":1,"device_count":1}"#) }
        // The Mac's clock, moved on by the time it spent asleep.
        var asleep: TimeInterval = 0
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial,
                                               now: { Date().addingTimeInterval(asleep) })
        XCTAssertTrue(register(registration, email: "ada@example.com", key: "AMP-A"))
        LicenseServerStub.answer = { _ in (200, #"{"valid":true,"license":{"product":"ampere","email":"ada@example.com","name":"Ada","max_devices":1,"device_count":1}}"#) }
        func verifies() -> Int { LicenseServerStub.calls.filter { $0.path == "/api/pub/license/verify" }.count }
        XCTAssertEqual(verifies(), 0)

        registration.startVerifying(firstAfter: 0.05, wakeDelay: 0.5)
        waitUntil(verifies() == 1)
        XCTAssertEqual(verifies(), 1)
        let wait = try XCTUnwrap(registration.verifyDue).timeIntervalSinceNow
        XCTAssertTrue(wait > 22 * 3600 - 5 && wait < 26 * 3600, "\(wait)")

        // Two days asleep, of which the timer has counted nothing: the
        // verify is overdue at the wake, and runs shortly after it.
        asleep = 2 * 86_400
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(verifies(), 1, "not at the wake: the network is not back yet")
        waitUntil(verifies() == 2)
        XCTAssertEqual(verifies(), 2)
        let next = try XCTUnwrap(registration.verifyDue).timeIntervalSince(Date().addingTimeInterval(asleep))
        XCTAssertTrue(next > 22 * 3600 - 5 && next < 26 * 3600, "the one after it is a day from the wake: \(next)")
        XCTAssertTrue(registration.isRegistered)
    }

    func testWindowOpened_DropsAFormErrorButKeepsWhyARegistrationEnded() {
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        registration.lastError = "Invalid license key"
        registration.windowOpened()
        XCTAssertNil(registration.lastError, "an earlier attempt's error does not greet the next opening")
        registration.lastError = RegistrationManager.lapsedMessage
        registration.windowOpened()
        XCTAssertEqual(registration.lastError, RegistrationManager.lapsedMessage)
        XCTAssertTrue(LicenseServerStub.calls.isEmpty, "an unregistered copy asks nothing when the window opens")
    }

    /// Opening the window asks the server for the registration as it stands,
    /// so a Mac that joined the key since the last check is counted at once.
    func testWindowOpened_ChecksTheRegistrationSoTheMacsInUseAreCurrent() {
        LicenseServerStub.answer = { _ in (200, #"{"product":"ampere","email":"ada@example.com","name":"Ada","max_devices":5,"device_count":1}"#) }
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        XCTAssertTrue(register(registration, email: "ada@example.com", key: "AMP-A"))
        XCTAssertEqual(RegistrationManager.usage(macs: registration.deviceCount, of: registration.maxDevices), "Macs in use: 1 of 5")

        LicenseServerStub.answer = { _ in (200, #"{"valid":true,"license":{"product":"ampere","email":"ada@example.com","name":"Ada","max_devices":5,"device_count":2}}"#) }
        registration.windowOpened()
        waitUntil(registration.deviceCount == 2)
        XCTAssertEqual(LicenseServerStub.calls.last?.path, "/api/pub/license/verify")
        XCTAssertEqual(RegistrationManager.usage(macs: registration.deviceCount, of: registration.maxDevices), "Macs in use: 2 of 5")
        XCTAssertTrue(registration.isRegistered)
    }

    /// Deregister clicked while the window's own check is still on the wire:
    /// its answer speaks of a registration this copy no longer holds, so it
    /// changes nothing. Without the guard, a late "valid" would mark the copy
    /// registered again.
    func testAVerifyAnswerForARegistrationThatEnded_ChangesNothing() {
        LicenseServerStub.answer = { path in
            path.hasSuffix("/deregister")
                ? (200, #""License deregistered""#)
                : (200, #"{"product":"ampere","email":"ada@example.com","name":"Ada","max_devices":5,"device_count":2}"#)
        }
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        XCTAssertTrue(register(registration, email: "ada@example.com", key: "AMP-A"))
        // What a check sent now would carry back with its answer.
        let asked = registration.registrationGeneration
        let deregistered = expectation(description: "deregistered")
        registration.deregister { _ in deregistered.fulfill() }
        wait(for: [deregistered], timeout: 5)
        XCTAssertFalse(registration.isRegistered)
        XCTAssertNil(registration.deviceCount, "a Mac off the key keeps no count of the key's Macs")

        let lateValid: [String: Any] = ["valid": true, "license": ["name": "Ada", "max_devices": 5, "device_count": 3]]
        registration.applyVerification(lateValid, askedUnder: asked)
        XCTAssertFalse(registration.isRegistered, "a late yes does not register a deregistered copy again")
        XCTAssertNil(registration.deviceCount)
        registration.applyVerification(["valid": false], askedUnder: asked)
        XCTAssertNil(registration.lastError, "a deliberate deregistration is not reported as a lapse")
        XCTAssertFalse(RegistrationManager(defaults: defaults, deviceSerial: Self.serial).isRegistered)

        // Registered again, to another address: an answer asked under the
        // old registration still changes nothing.
        XCTAssertTrue(register(registration, email: "bob@example.com", key: "AMP-B"))
        registration.applyVerification(lateValid, askedUnder: asked)
        XCTAssertEqual(registration.deviceCount, 2, "the count stays the one this registration's own answer gave")
    }

    /// Deregistered and registered again to the same email while a check of
    /// the first registration was still on the wire, and the server answered
    /// it after the deregistration: "not valid" is true of the registration
    /// it was asked about and false of the one this copy now holds. Taken for
    /// the new one, it would end it, report a lapse, and (through the bounds
    /// lock) reset the charge bounds. The registration's own check still
    /// ends it, and a check that only refreshes the key's facts does not
    /// invalidate another in flight.
    func testAStaleNotValidCannotEndARegistrationMadeAgainToTheSameEmail() {
        LicenseServerStub.answer = { path in
            path.hasSuffix("/deregister")
                ? (200, #""License deregistered""#)
                : (200, #"{"product":"ampere","email":"ada@example.com","name":"Ada","max_devices":5,"device_count":1}"#)
        }
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        XCTAssertTrue(register(registration, email: "ada@example.com", key: "AMP-A"))
        let asked = registration.registrationGeneration
        let deregistered = expectation(description: "deregistered")
        registration.deregister { _ in deregistered.fulfill() }
        wait(for: [deregistered], timeout: 5)
        XCTAssertTrue(register(registration, email: "ada@example.com", key: "AMP-A"))
        XCTAssertNotEqual(registration.registrationGeneration, asked)

        registration.applyVerification(["valid": false], askedUnder: asked)
        XCTAssertTrue(registration.isRegistered, "the answer is about the registration that ended, not this one")
        XCTAssertNil(registration.lastError)
        XCTAssertTrue(RegistrationManager(defaults: defaults, deviceSerial: Self.serial).isRegistered)

        let current = registration.registrationGeneration
        registration.applyVerification(["valid": true, "license": ["name": "Ada B.", "max_devices": 5, "device_count": 2]],
                                       askedUnder: current)
        XCTAssertEqual(registration.name, "Ada B.")
        XCTAssertEqual(registration.registrationGeneration, current, "refreshing the key's facts is not a new registration")

        registration.applyVerification(["valid": false], askedUnder: current)
        XCTAssertFalse(registration.isRegistered, "the current registration's own check still ends it")
        XCTAssertEqual(registration.lastError, RegistrationManager.lapsedMessage)
    }

    // MARK: The key the window shows (the owner's ask, 2026-12-25)

    /// The registered window shows the key, as DBClient's License pane
    /// does, so the server's own spelling of it is read off its answers. A
    /// server that names none, or nonsense, names none: an empty key never
    /// takes the place of the one a copy holds.
    func testLicenseFacts_ReadTheKey() throws {
        XCTAssertEqual(try facts(#"{"license_key":"AMP-AAAAA-BBBBB","max_devices":5}"#).key, "AMP-AAAAA-BBBBB")
        XCTAssertEqual(try facts(#"{"license_key":"  AMP-AAAAA-BBBBB\n"}"#).key, "AMP-AAAAA-BBBBB")
        for unsaid in [#"{"name":"Ada"}"#, #"{"license_key":""}"#, #"{"license_key":"   "}"#, #"{"license_key":null}"#, #"{"license_key":5}"#] {
            XCTAssertNil(try facts(unsaid).key, unsaid)
        }
    }

    /// What the window shows under Registration Key is the key the server
    /// holds this Mac under. Registering keeps the server's spelling of it,
    /// or the typed one where the answer names none. A check that names
    /// another key replaces the one the copy held, for the next launch
    /// too: this Mac is on two keys of the address (another account on the
    /// Mac registered the second), the server answers for the later
    /// registration, and the name, the Macs and the kind it sends are that
    /// key's, so the window would otherwise show one key's facts under the
    /// other. A check that names no key leaves the one held. Learning the
    /// key is not a new registration, so a second check in flight keeps its
    /// say, and an answer about a registration that ended names nothing.
    func testTheKeyShown_IsTheOneTheServerHoldsThisMacUnder() {
        LicenseServerStub.answer = { path in
            path.hasSuffix("/deregister")
                ? (200, #""License deregistered""#)
                : (200, #"{"license_key":"AMP-FREE1-00001","product":"ampere","email":"ada@example.com","name":"Ada","max_devices":1,"device_count":1,"is_trial":true}"#)
        }
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        XCTAssertTrue(register(registration, email: "ada@example.com", key: " amp-free1-00001 "))
        XCTAssertEqual(registration.licenseKey, "AMP-FREE1-00001")
        XCTAssertEqual(registration.tier, .free)
        let generation = registration.registrationGeneration

        // A check that names no key, or an empty one: the key held stays.
        registration.applyVerification(["valid": true, "license": ["name": "Ada", "max_devices": 1, "device_count": 1, "is_trial": true]],
                                       askedUnder: generation)
        registration.applyVerification(["valid": true, "license": ["license_key": " ", "name": "Ada B.", "max_devices": 1, "device_count": 1, "is_trial": true]],
                                       askedUnder: generation)
        XCTAssertEqual(registration.licenseKey, "AMP-FREE1-00001")
        XCTAssertEqual(registration.name, "Ada B.", "the rest of that answer still counts")

        // The Mac is on a paid key of the same address as well, registered
        // later: the check answers for that one, and the window shows it.
        LicenseServerStub.answer = { _ in (200, #"{"valid":true,"license":{"license_key":"AMP-PAID1-00001","product":"ampere","email":"ada@example.com","name":"Ada B.","max_devices":5,"device_count":2,"is_trial":false}}"#) }
        registration.verify()
        waitUntil(registration.licenseKey == "AMP-PAID1-00001")
        XCTAssertEqual(registration.licenseKey, "AMP-PAID1-00001")
        XCTAssertEqual(registration.tier, .paid, "the kind is the same key's")
        XCTAssertEqual(RegistrationManager.usage(macs: registration.deviceCount, of: registration.maxDevices), "Macs in use: 2 of 5")
        XCTAssertTrue(registration.isRegistered)
        XCTAssertNil(registration.lastError)
        XCTAssertEqual(registration.registrationGeneration, generation, "learning the key is not a new registration")
        XCTAssertNil(LicenseServerStub.calls.last?.body["license_key"], "the check itself still sends no key")
        let relaunched = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        XCTAssertEqual(relaunched.licenseKey, "AMP-PAID1-00001", "kept for the next launch")
        XCTAssertEqual(relaunched.tier, .paid)

        // Off the key, the copy keeps it for the form, and an answer about
        // the registration that ended names nothing here.
        let deregistered = expectation(description: "deregistered")
        registration.deregister { _ in deregistered.fulfill() }
        wait(for: [deregistered], timeout: 5)
        registration.applyVerification(["valid": true, "license": ["license_key": "AMP-LATE1-00001", "name": "Ada", "max_devices": 5, "device_count": 3]],
                                       askedUnder: generation)
        XCTAssertFalse(registration.isRegistered)
        XCTAssertEqual(registration.licenseKey, "AMP-PAID1-00001")

        // A server that answers a registration without naming the key
        // leaves the typed one, trimmed and in capitals.
        LicenseServerStub.answer = { _ in (200, #"{"product":"ampere","email":"ada@example.com","name":"Ada","max_devices":5,"device_count":1}"#) }
        XCTAssertTrue(register(registration, email: "ada@example.com", key: " amp-typed-00001 "))
        XCTAssertEqual(registration.licenseKey, "AMP-TYPED-00001")
    }

    /// A key's facts change hands with the key. An answer that names
    /// another key and leaves out the name or the Macs in use says nothing
    /// of them for that key, and the held key's must not be shown in their
    /// place: AMP-NEW came up as Ada's, in use on "4 of 2" Macs, and was
    /// kept that way for the next launch. They are unknown until an answer
    /// says. The same answer about the key held leaves them as they are,
    /// and a key that comes back in another case is the key held.
    func testAnotherKey_NeverInheritsTheFactsOfTheKeyBefore() throws {
        func held(in defaults: UserDefaults, key: String?) -> RegistrationManager {
            defaults.set("https://license.test", forKey: "registration.serverURL")
            defaults.set(true, forKey: "registration.active")
            defaults.set("ada@example.com", forKey: "registration.email")
            defaults.set("Ada", forKey: "registration.name")
            defaults.set(key, forKey: "registration.licenseKey")
            defaults.set(5, forKey: "registration.maxDevices")
            defaults.set(4, forKey: "registration.deviceCount")
            return RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        }
        func usage(_ registration: RegistrationManager) -> String? {
            RegistrationManager.usage(macs: registration.deviceCount, of: registration.maxDevices)
        }
        let registration = held(in: defaults, key: "AMP-OLD")
        let generation = registration.registrationGeneration
        XCTAssertEqual(usage(registration), "Macs in use: 4 of 5")

        // About the key held, named or not: what is left out stays.
        for sameKey in [["max_devices": 5], ["license_key": "AMP-OLD", "max_devices": 5]] as [[String: Any]] {
            registration.applyVerification(["valid": true, "license": sameKey], askedUnder: generation)
            XCTAssertEqual(registration.name, "Ada")
            XCTAssertEqual(usage(registration), "Macs in use: 4 of 5")
        }
        // The key held in another case is the key held: the server reads
        // keys without regard to it. Its spelling is taken, nothing else.
        XCTAssertTrue(RegistrationManager.sameKey("amp-old", "AMP-OLD"))
        XCTAssertFalse(RegistrationManager.sameKey("AMP-OLD", "AMP-NEW"))
        XCTAssertFalse(RegistrationManager.sameKey("AMP-OLD", ""))
        registration.applyVerification(["valid": true, "license": ["license_key": "amp-old", "max_devices": 5]],
                                       askedUnder: generation)
        XCTAssertEqual(registration.licenseKey, "amp-old")
        XCTAssertEqual(registration.name, "Ada")
        XCTAssertEqual(usage(registration), "Macs in use: 4 of 5")

        // Another key, and an answer that says only how many Macs it
        // registers: no name and no count are known for it.
        registration.applyVerification(["valid": true, "license": ["license_key": "AMP-NEW", "max_devices": 2]],
                                       askedUnder: generation)
        XCTAssertEqual(registration.licenseKey, "AMP-NEW")
        XCTAssertEqual(registration.maxDevices, 2)
        XCTAssertEqual(registration.name, "", "the name kept was the other key's")
        XCTAssertNil(registration.deviceCount, "and so was the count of Macs in use")
        XCTAssertNil(usage(registration), "no line while the count is not known")
        XCTAssertTrue(registration.isRegistered)
        XCTAssertEqual(registration.email, "ada@example.com", "the address is the registration's, not the key's")
        XCTAssertEqual(registration.registrationGeneration, generation, "learning the key is not a new registration")
        let relaunched = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        XCTAssertEqual(relaunched.licenseKey, "AMP-NEW")
        XCTAssertEqual(relaunched.name, "", "nothing of the other key's is kept for the next launch either")
        XCTAssertNil(relaunched.deviceCount)
        XCTAssertEqual(relaunched.maxDevices, 2)

        // The next answer says, and from there on an answer that leaves
        // them out leaves them alone: they are this key's now.
        registration.applyVerification(["valid": true, "license": ["license_key": "AMP-NEW", "name": "Grace", "max_devices": 2, "device_count": 1]],
                                       askedUnder: generation)
        registration.applyVerification(["valid": true, "license": ["license_key": "AMP-NEW", "max_devices": 2]],
                                       askedUnder: generation)
        XCTAssertEqual(registration.name, "Grace")
        XCTAssertEqual(usage(registration), "Macs in use: 1 of 2")

        // A copy that kept no key (preferences edited by hand) cannot say
        // which key the facts it kept were for: the key it learns comes
        // with its own, or with none.
        let suite = try XCTUnwrap(UserDefaults(suiteName: folder.appendingPathComponent("keyless").path))
        let keyless = held(in: suite, key: nil)
        XCTAssertTrue(keyless.isRegistered && keyless.licenseKey.isEmpty)
        keyless.applyVerification(["valid": true, "license": ["license_key": "AMP-NEW", "max_devices": 2]],
                                  askedUnder: keyless.registrationGeneration)
        XCTAssertEqual(keyless.licenseKey, "AMP-NEW")
        XCTAssertEqual(keyless.name, "")
        XCTAssertNil(usage(keyless))
    }

    /// The registered window has a line for the key, between whose license
    /// it is and the Macs in use. A copy marked registered with no key kept
    /// (preferences edited by hand; every build that registers keeps the
    /// key) has none, until a check brings the key.
    func testTheRegisteredWindow_HasALineForTheKey() {
        defaults.set(true, forKey: "registration.active")
        defaults.set("ada@example.com", forKey: "registration.email")
        defaults.set("Ada Lovelace", forKey: "registration.name")
        defaults.set(5, forKey: "registration.maxDevices")
        defaults.set(2, forKey: "registration.deviceCount")
        let keyless = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        XCTAssertTrue(keyless.isRegistered && keyless.licenseKey.isEmpty)
        let host = NSHostingView(rootView: RegistrationView(registration: keyless) {})
        let withoutKey = host.fittingSize
        XCTAssertEqual(withoutKey.width, 500)

        keyless.applyVerification(["valid": true, "license": ["license_key": "AMP-AAAAA-BBBBB-CCCCC-DDDDD", "name": "Ada Lovelace", "max_devices": 5, "device_count": 2]],
                                  askedUnder: keyless.registrationGeneration)
        XCTAssertEqual(keyless.licenseKey, "AMP-AAAAA-BBBBB-CCCCC-DDDDD")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        let withKey = host.fittingSize
        XCTAssertEqual(withKey.width, 500)
        // One line of 12 point text and the window's 10 points between rows.
        XCTAssertEqual(withKey.height - withoutKey.height, 25, accuracy: 4)

        // A relaunch draws the same window: the key was kept.
        let relaunched = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        XCTAssertEqual(NSHostingView(rootView: RegistrationView(registration: relaunched) {}).fittingSize.height,
                       withKey.height, accuracy: 1)

        // The longest key the server takes (64 characters) wraps inside
        // the window instead of widening it or being cut short.
        let long = String(repeating: "AMP-ABCDE-", count: 6) + "ABCD"
        XCTAssertEqual(long.count, 64)
        keyless.applyVerification(["valid": true, "license": ["license_key": long, "name": "Ada Lovelace", "max_devices": 5, "device_count": 2]],
                                  askedUnder: keyless.registrationGeneration)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertEqual(host.fittingSize.width, 500)
        XCTAssertGreaterThan(host.fittingSize.height, withKey.height + 8, "a second line, not a cut one")
    }

    // MARK: The free license (the owner's call, 2026-10-16)

    /// The server says which kind a key is with every answer (`is_trial`,
    /// the field DBClient's trial travels under). Unsaid, or nonsense, means
    /// bought: a paid registration can never be read as a free one.
    func testLicenseFacts_ReadWhetherTheKeyIsFree() throws {
        XCTAssertTrue(try facts(#"{"name":"Ada","max_devices":1,"is_trial":true}"#).isFree)
        XCTAssertFalse(try facts(#"{"name":"Ada","max_devices":5,"is_trial":false}"#).isFree)
        for unsaid in [#"{"name":"Ada","max_devices":5}"#, #"{"is_trial":null}"#, #"{"is_trial":"yes"}"#] {
            XCTAssertFalse(try facts(unsaid).isFree, unsaid)
        }
    }

    func testTier_FollowsTheRegistrationAndTheKind() {
        XCTAssertEqual(RegistrationManager.tier(registered: false, free: false), .unlicensed)
        XCTAssertEqual(RegistrationManager.tier(registered: false, free: true), .unlicensed,
                       "a free key the copy is not registered to allows nothing")
        XCTAssertEqual(RegistrationManager.tier(registered: true, free: true), .free)
        XCTAssertEqual(RegistrationManager.tier(registered: true, free: false), .paid)
        // The first month is a free license's alone, and only while this
        // Mac is registered to it.
        XCTAssertEqual(RegistrationManager.tier(registered: true, free: true, full: true), .freeFull)
        XCTAssertEqual(RegistrationManager.tier(registered: true, free: false, full: true), .paid)
        XCTAssertEqual(RegistrationManager.tier(registered: false, free: true, full: true), .unlicensed)
        XCTAssertEqual([LicenseTier.unlicensed, .free, .freeFull, .paid].map(\.unlocksPaidFeatures),
                       [false, false, true, true])
    }

    /// Existing paid users: a registration made by a build from before the
    /// free license stored no kind. It is a paid one, since every key before
    /// then was bought, so the update locks nothing: not the bounds, not
    /// Keep Awake. The first verify after the update says so too, and a
    /// server that says nothing of the kind leaves it paid.
    func testARegistrationFromAnEarlierBuild_IsAPaidOne() {
        defaults.set(true, forKey: "registration.active")
        defaults.set("ada@example.com", forKey: "registration.email")
        defaults.set("AMP-AAAAA-BBBBB", forKey: "registration.licenseKey")
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        XCTAssertTrue(registration.isRegistered)
        XCTAssertFalse(registration.isFree)
        XCTAssertEqual(registration.tier, .paid)

        var tiers: [LicenseTier] = []
        let subscription = registration.tierPublisher.sink { tiers.append($0) }
        defer { subscription.cancel() }
        waitUntil(!tiers.isEmpty)
        XCTAssertEqual(tiers, [.paid], "the publisher opens with the tier in force")

        LicenseServerStub.answer = { _ in (200, #"{"valid":true,"license":{"product":"ampere","email":"ada@example.com","name":"Ada","max_devices":5,"device_count":1,"is_trial":false}}"#) }
        registration.verify()
        waitUntil(registration.maxDevices == 5)
        XCTAssertEqual(registration.tier, .paid)
        LicenseServerStub.answer = { _ in (200, #"{"valid":true,"license":{"product":"ampere","email":"ada@example.com","name":"Ada King","max_devices":5}}"#) }
        registration.verify()
        waitUntil(registration.name == "Ada King")
        XCTAssertEqual(registration.tier, .paid, "a server that says nothing of the kind leaves a paid key paid")
        waitUntil(false, timeout: 0.2)
        XCTAssertEqual(tiers, [.paid], "nothing of this moved the tier")
        XCTAssertEqual(RegistrationManager(defaults: defaults, deviceSerial: Self.serial).tier, .paid)
    }

    /// The free license, end to end: asked for with a name and an address,
    /// the key comes by mail and never in the answer; entered, it registers
    /// through the ordinary register call and the copy is on the free tier;
    /// the daily check that ends it says so in the free license's words.
    func testRequestFreeLicense_MailsTheKey_AndTheKeyRegistersTheFreeTier() {
        LicenseServerStub.answer = { path in
            path.hasSuffix("/trial")
                ? (200, #"{"product":"ampere","email":"ada@example.com","name":"Ada Lovelace","device_serial":"C02TEST12345","max_devices":1,"device_count":0,"is_trial":true,"status":"available"}"#)
                : (200, #"{"license_key":"AMP-FREE1-00001","product":"ampere","email":"ada@example.com","name":"Ada Lovelace","device_serial":"C02TEST12345","max_devices":1,"device_count":1,"is_trial":true,"status":"active"}"#)
        }
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        var tiers: [LicenseTier] = []
        // Each tier must arrive once the registration's own properties agree
        // with it: a subscriber that saw them mid-change would act, and let
        // the window draw, the old state (see tierPublisher).
        var deliveredMidChange = false
        let subscription = registration.tierPublisher.sink { tier in
            tiers.append(tier)
            if registration.tier != tier { deliveredMidChange = true }
        }
        defer { subscription.cancel() }

        // A form with nothing of the free license's in it asks nothing.
        XCTAssertFalse(requestFreeLicense(registration, name: "  ", email: "ada@example.com"))
        XCTAssertEqual(registration.lastError, "Enter your name and the email address the free license should be issued to")
        XCTAssertTrue(LicenseServerStub.calls.isEmpty)

        XCTAssertTrue(requestFreeLicense(registration, name: " Ada Lovelace ", email: " Ada@Example.com "))
        XCTAssertFalse(registration.isRegistered, "the key is in the mail, not in the answer")
        XCTAssertTrue(registration.isFree)
        XCTAssertEqual(registration.licenseKey, "")
        XCTAssertEqual(registration.email, "ada@example.com")
        XCTAssertEqual(registration.name, "Ada Lovelace")
        XCTAssertNil(registration.lastError)
        XCTAssertEqual(registration.tier, .unlicensed)
        let asked = LicenseServerStub.calls.last
        XCTAssertEqual(asked?.path, "/api/pub/license/trial")
        XCTAssertEqual(asked?.body["name"] as? String, "Ada Lovelace")
        XCTAssertEqual(asked?.body["email"] as? String, "ada@example.com")
        XCTAssertEqual(asked?.body["device_serial"] as? String, Self.serial)
        XCTAssertEqual(asked?.body["product"] as? String, "ampere")
        XCTAssertNotNil(asked?.body["app_version"], "the version says this build takes the key from its mailbox")
        XCTAssertTrue(saysItReadsTheMonthsEnd(asked), "so the key's mail can say the month starts at registering")
        XCTAssertEqual(asked?.body.count, 6, "and nothing more goes along")
        // What the window says meanwhile, and after a launch.
        XCTAssertTrue(RegistrationManager.pendingFreeKeyMessage(email: registration.email).contains("emailed to ada@example.com"))
        let waiting = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        XCTAssertTrue(waiting.isFree && !waiting.isRegistered && waiting.licenseKey.isEmpty)

        // The key, entered from the mail, registers like any key.
        XCTAssertTrue(register(registration, email: "ada@example.com", key: "amp-free1-00001"))
        XCTAssertTrue(registration.isRegistered)
        XCTAssertTrue(registration.isFree)
        XCTAssertEqual(registration.tier, .free)
        XCTAssertEqual(registration.maxDevices, 1)
        XCTAssertEqual(LicenseServerStub.calls.last?.path, "/api/pub/license/register")
        XCTAssertEqual(LicenseServerStub.calls.last?.body["license_key"] as? String, "AMP-FREE1-00001")
        XCTAssertEqual(RegistrationManager(defaults: defaults, deviceSerial: Self.serial).tier, .free, "kept for the next launch")

        // Off the key (released, or this Mac deregistered elsewhere): the
        // check ends it in the free license's words, the key stays in the
        // form, and the window keeps saying why until the next attempt.
        LicenseServerStub.answer = { _ in (200, #"{"valid":false}"#) }
        registration.verify()
        waitUntil(!registration.isRegistered)
        XCTAssertEqual(registration.tier, .unlicensed)
        XCTAssertTrue(registration.isFree)
        XCTAssertEqual(registration.licenseKey, "AMP-FREE1-00001")
        XCTAssertEqual(registration.lastError, RegistrationManager.freeLapsedMessage)
        registration.windowOpened()
        XCTAssertEqual(registration.lastError, RegistrationManager.freeLapsedMessage)
        waitUntil(tiers.count == 3)
        XCTAssertEqual(tiers, [.unlicensed, .free, .unlicensed], "each change once: the publisher drops repeats")
        XCTAssertFalse(deliveredMidChange, "every tier arrived after the registration had changed, never during")
    }

    /// A refusal — the address or this Mac already had one, a mail that
    /// could not go — reaches the user in the server's words and changes
    /// nothing. A paid key registered afterwards is a paid registration:
    /// the kind follows the key, not the request that came before.
    func testRequestFreeLicense_ARefusalIsShownInTheServersWords_AndAPaidKeyIsPaid() {
        let refused = "A free license was already issued to this email address."
        LicenseServerStub.answer = { path in
            path.hasSuffix("/trial")
                ? (403, "\"\(refused)\"")
                : (200, #"{"license_key":"AMP-PAID1-00001","product":"ampere","email":"ada@example.com","name":"Ada","max_devices":5,"device_count":1,"is_trial":false}"#)
        }
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial)
        XCTAssertFalse(requestFreeLicense(registration, name: "Ada", email: "ada@example.com"))
        XCTAssertEqual(registration.lastError, refused)
        XCTAssertFalse(registration.isFree)
        XCTAssertFalse(registration.isRegistered)

        XCTAssertTrue(register(registration, email: "ada@example.com", key: "AMP-PAID1-00001"))
        XCTAssertEqual(registration.tier, .paid)
        XCTAssertNil(registration.lastError)
    }

    // MARK: The free license's first month (the owner's call, 2026-12-31)

    /// The server names the moment the month ends with every answer about a
    /// free license whose month has started (`full_until`). Unsaid, or
    /// anything that is no moment, means none.
    func testLicenseFacts_ReadTheFirstMonthsEnd() throws {
        let end = try XCTUnwrap(LicenseFacts.moment("2027-01-31T20:00:00Z"))
        XCTAssertEqual(end.timeIntervalSince1970, 1_801_425_600)
        XCTAssertEqual(try facts(#"{"is_trial":true,"full_until":"2027-01-31T20:00:00Z"}"#).fullUntil, end)
        XCTAssertEqual(try facts(#"{"is_trial":true,"full_until":"2027-01-31T20:00:00.000Z"}"#).fullUntil, end)
        XCTAssertEqual(try facts(#"{"is_trial":true,"full_until":"2027-02-01T04:00:00+08:00"}"#).fullUntil, end)
        for unsaid in [#"{"is_trial":true}"#, #"{"full_until":null}"#, #"{"full_until":""}"#,
                       #"{"full_until":"2027-01-31"}"#, #"{"full_until":1801425600}"#, #"{"full_until":true}"#] {
            XCTAssertNil(try facts(unsaid).fullUntil, unsaid)
        }
    }

    /// The copy goes by the day: the two features are its to use through
    /// the end of the day the server's moment falls on, on the Mac's own
    /// calendar. That is the day the windows name, every Mac has all of it,
    /// and none has less than the month the server counted.
    func testTheFirstMonth_RunsThroughTheEndOfTheDayItsMomentFallsOn() throws {
        let until = try XCTUnwrap(LicenseFacts.moment("2027-01-31T20:00:00Z"))
        var losAngeles = Calendar(identifier: .gregorian)
        losAngeles.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))

        // Noon on January 31 in Los Angeles: through that day there.
        let westEnd = RegistrationManager.fullEnd(for: until, calendar: losAngeles)
        XCTAssertEqual(westEnd, LicenseFacts.moment("2027-02-01T08:00:00Z"))
        // 5 in the morning of February 1 in Tokyo: through that day there.
        let eastEnd = RegistrationManager.fullEnd(for: until, calendar: tokyo)
        XCTAssertEqual(eastEnd, LicenseFacts.moment("2027-02-01T15:00:00Z"))
        for end in [westEnd, eastEnd] {
            XCTAssertGreaterThan(end, until, "never less than the server counted")
        }

        func runs(_ now: Date, _ calendar: Calendar, registered: Bool = true, free: Bool = true) -> Bool {
            RegistrationManager.fullRuns(registered: registered, free: free, until: until, now: now, calendar: calendar)
        }
        XCTAssertTrue(runs(westEnd.addingTimeInterval(-1), losAngeles), "the last second of the day named")
        XCTAssertFalse(runs(westEnd, losAngeles), "and not the next day's first")
        XCTAssertTrue(runs(westEnd, tokyo), "where the moment falls on a later day, that day")
        XCTAssertFalse(runs(eastEnd, tokyo))
        XCTAssertFalse(runs(until, losAngeles, registered: false), "no month off the key")
        XCTAssertFalse(runs(until, losAngeles, free: false), "and none for a bought key")
        XCTAssertFalse(RegistrationManager.fullRuns(registered: true, free: true, until: nil, now: until),
                       "nor before the server has named its end")

        // The days left count today: 1 on the last day.
        func left(_ now: String) throws -> Int {
            RegistrationManager.fullDaysLeft(until: until, now: try XCTUnwrap(LicenseFacts.moment(now)), calendar: losAngeles)
        }
        XCTAssertEqual(try left("2027-01-01T20:00:00Z"), 31)
        XCTAssertEqual(try left("2027-01-29T20:00:00Z"), 3)
        XCTAssertEqual(try left("2027-01-31T08:00:00Z"), 1, "from the first minute of the last day")
        XCTAssertEqual(try left("2027-02-01T07:59:59Z"), 1, "to its last")
    }

    /// A free key registered by this build: the call says the build reads
    /// the month's end, the answer carries it, and the copy has both
    /// features through that day, across a relaunch. When the day is over
    /// the copy moves to the plain free tier by itself, says so with a note
    /// that stays until it is dismissed, and a relaunch keeps all of it.
    func testAFreeKeysFirstMonth_UnlocksBoth_AndEndsWithItsLastDay() throws {
        let until = try XCTUnwrap(LicenseFacts.moment("2027-01-31T20:00:00Z"))
        let clock = TestClock(try XCTUnwrap(LicenseFacts.moment("2026-12-31T20:00:00Z")))
        LicenseServerStub.answer = { _ in (200, Self.freeKey(fullUntil: "2027-01-31T20:00:00Z")) }
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial, now: { clock.now })
        var tiers: [LicenseTier] = []
        var deliveredMidChange = false
        let subscription = registration.tierPublisher.sink { tier in
            tiers.append(tier)
            if registration.tier != tier { deliveredMidChange = true }
        }
        defer { subscription.cancel() }

        XCTAssertTrue(register(registration, email: "ada@example.com", key: "AMP-FREE1-00001"))
        XCTAssertTrue(saysItReadsTheMonthsEnd(LicenseServerStub.calls.last), "the server starts the month only for a build that says so")
        XCTAssertEqual(registration.fullUntil, until)
        XCTAssertEqual(registration.tier, .freeFull)
        XCTAssertTrue(registration.isFree, "a free license all the same")
        XCTAssertTrue(registration.fullRunning)
        XCTAssertEqual(registration.fullDaysLeft, RegistrationManager.fullDaysLeft(until: until, now: clock.now))
        XCTAssertFalse(registration.fullEndedNotice)
        waitUntil(tiers.count == 2)
        XCTAssertEqual(tiers, [.unlicensed, .freeFull], "straight to the month, with no plain free tier between that would reset the bounds")

        // A relaunch inside the month: the same, before any check.
        let relaunched = RegistrationManager(defaults: defaults, deviceSerial: Self.serial, now: { clock.now })
        XCTAssertEqual(relaunched.tier, .freeFull)
        XCTAssertEqual(relaunched.fullUntil, until)

        // The last second of the last day, then the day after.
        let end = RegistrationManager.fullEnd(for: until)
        clock.now = end.addingTimeInterval(-1)
        registration.settleTier()
        XCTAssertEqual(registration.tier, .freeFull)
        XCTAssertEqual(registration.fullDaysLeft, 1)
        clock.now = end
        registration.settleTier()
        XCTAssertEqual(registration.tier, .free, "over with the day, with nothing asked of the server")
        XCTAssertNil(registration.fullDaysLeft)
        XCTAssertFalse(registration.fullRunning)
        XCTAssertTrue(registration.fullEndedNotice, "and the copy says why the bounds went back")
        XCTAssertEqual(registration.fullUntil, until, "the day stays known, for the note and the window")
        XCTAssertTrue(registration.isRegistered, "the free license itself goes on")
        waitUntil(tiers.count == 3)
        XCTAssertEqual(tiers, [.unlicensed, .freeFull, .free])
        XCTAssertFalse(deliveredMidChange)

        // The note is owed until it is dismissed, across a relaunch, and
        // not after.
        let after = RegistrationManager(defaults: defaults, deviceSerial: Self.serial, now: { clock.now })
        XCTAssertEqual(after.tier, .free)
        XCTAssertTrue(after.fullEndedNotice)
        after.dismissFullEndedNotice()
        XCTAssertFalse(after.fullEndedNotice)
        let dismissed = RegistrationManager(defaults: defaults, deviceSerial: Self.serial, now: { clock.now })
        XCTAssertFalse(dismissed.fullEndedNotice)
        XCTAssertEqual(dismissed.tier, .free)
    }

    /// Existing free users: a registration an earlier build made holds no
    /// month. This build's first check says it reads the month's end, which
    /// is what starts the month on the server, and the answer's moment
    /// unlocks both features from then on.
    func testAnExistingFreeLicense_GetsItsMonthAtThisBuildsFirstCheck() throws {
        defaults.set(true, forKey: "registration.active")
        defaults.set(true, forKey: "registration.free")
        defaults.set("ada@example.com", forKey: "registration.email")
        defaults.set("Ada Lovelace", forKey: "registration.name")
        defaults.set("AMP-FREE1-00001", forKey: "registration.licenseKey")
        defaults.set(1, forKey: "registration.maxDevices")
        defaults.set(1, forKey: "registration.deviceCount")
        let clock = TestClock(try XCTUnwrap(LicenseFacts.moment("2026-12-31T20:00:00Z")))
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial, now: { clock.now })
        XCTAssertEqual(registration.tier, .free, "nothing changes before the server has said")
        XCTAssertNil(registration.fullUntil)
        XCTAssertFalse(registration.fullEndedNotice)
        var tiers: [LicenseTier] = []
        let subscription = registration.tierPublisher.sink { tiers.append($0) }
        defer { subscription.cancel() }

        LicenseServerStub.answer = { _ in (200, #"{"valid":true,"license":\#(Self.freeKey(fullUntil: "2027-01-31T20:00:00Z"))}"#) }
        registration.verify()
        waitUntil(registration.fullUntil != nil)
        XCTAssertTrue(saysItReadsTheMonthsEnd(LicenseServerStub.calls.last))
        XCTAssertEqual(LicenseServerStub.calls.last?.path, "/api/pub/license/verify")
        XCTAssertEqual(registration.fullUntil, LicenseFacts.moment("2027-01-31T20:00:00Z"))
        XCTAssertEqual(registration.tier, .freeFull)
        XCTAssertFalse(registration.fullEndedNotice)
        waitUntil(tiers.count == 2)
        XCTAssertEqual(tiers, [.free, .freeFull])
        XCTAssertEqual(RegistrationManager(defaults: defaults, deviceSerial: Self.serial, now: { clock.now }).tier,
                       .freeFull, "kept for the next launch")

        // A server that says nothing of the month (one from before it)
        // leaves a free license as it was.
        let plain = try scratchDefaults("plain")
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix("registration.") && !key.hasPrefix("registration.full") {
            plain.set(value, forKey: key)
        }
        let unsaid = RegistrationManager(defaults: plain, deviceSerial: Self.serial, now: { clock.now })
        XCTAssertEqual(unsaid.tier, .free)
        LicenseServerStub.answer = { _ in (200, #"{"valid":true,"license":\#(Self.freeKey(fullUntil: nil, name: "Ada King"))}"#) }
        unsaid.verify()
        waitUntil(unsaid.name == "Ada King")
        XCTAssertEqual(unsaid.tier, .free)
        XCTAssertNil(unsaid.fullUntil)
        XCTAssertNil(plain.object(forKey: "registration.fullUntil"))
        XCTAssertNil(plain.object(forKey: "registration.fullRunning"), "a copy that never had the month keeps no word of one")
        XCTAssertNil(plain.object(forKey: "registration.fullEndedNotice"))
    }

    /// The month ran out while the app was not running: the launch after it
    /// is on the plain free tier from its first line, which is the tier the
    /// monitor is built on, and raises the note the copy would have raised
    /// at that moment. A key registered after its month was over never had
    /// the two features on this copy, so there is nothing to say.
    func testAMonthThatRanOutWhileTheAppWasNotRunning_IsSaidAtTheNextLaunch() throws {
        let until = try XCTUnwrap(LicenseFacts.moment("2027-01-31T20:00:00Z"))
        let clock = TestClock(try XCTUnwrap(LicenseFacts.moment("2027-01-15T20:00:00Z")))
        LicenseServerStub.answer = { _ in (200, Self.freeKey(fullUntil: "2027-01-31T20:00:00Z")) }
        let running = RegistrationManager(defaults: defaults, deviceSerial: Self.serial, now: { clock.now })
        XCTAssertTrue(register(running, email: "ada@example.com", key: "AMP-FREE1-00001"))
        XCTAssertEqual(running.tier, .freeFull)

        clock.now = RegistrationManager.fullEnd(for: until).addingTimeInterval(86_400 * 40)
        let launched = RegistrationManager(defaults: defaults, deviceSerial: Self.serial, now: { clock.now })
        XCTAssertEqual(launched.tier, .free)
        XCTAssertTrue(launched.fullEndedNotice)
        XCTAssertEqual(launched.fullUntil, until)
        XCTAssertTrue(RegistrationManager(defaults: defaults, deviceSerial: Self.serial, now: { clock.now }).fullEndedNotice,
                      "owed until it is dismissed, however many launches that takes")

        // Registered after the month: the day is known, and no note.
        let late = try scratchDefaults("late")
        late.set("https://license.test", forKey: "registration.serverURL")
        let registered = RegistrationManager(defaults: late, deviceSerial: Self.serial, now: { clock.now })
        XCTAssertTrue(register(registered, email: "ada@example.com", key: "AMP-FREE1-00001"))
        XCTAssertEqual(registered.tier, .free)
        XCTAssertEqual(registered.fullUntil, until)
        XCTAssertFalse(registered.fullEndedNotice)
        XCTAssertFalse(RegistrationManager(defaults: late, deviceSerial: Self.serial, now: { clock.now }).fullEndedNotice)
    }

    /// The month ends with nobody asking: a timer set for the end of its
    /// last day, and a look at the clock whenever the time on the Mac may
    /// have moved (a wake, a changed clock or time zone, a new day).
    func testTheMonthEndsByItself_WhenItsLastDayIsOver() throws {
        let until = try XCTUnwrap(LicenseFacts.moment("2027-01-31T20:00:00Z"))
        let end = RegistrationManager.fullEnd(for: until)
        LicenseServerStub.answer = { _ in (200, Self.freeKey(fullUntil: "2027-01-31T20:00:00Z")) }

        // The timer: set for the second and a half the day still has.
        let clock = TestClock(end.addingTimeInterval(-1.5))
        let timed = RegistrationManager(defaults: defaults, deviceSerial: Self.serial, now: { clock.now })
        XCTAssertTrue(register(timed, email: "ada@example.com", key: "AMP-FREE1-00001"))
        XCTAssertEqual(timed.tier, .freeFull)
        clock.now = end
        waitUntil(timed.tier == .free, timeout: 10)
        XCTAssertEqual(timed.tier, .free)
        XCTAssertTrue(timed.fullEndedNotice)

        // A timer that fires before the day is over (the clock was set
        // back since) ends nothing and sets itself anew.
        let early = try scratchDefaults("early")
        early.set("https://license.test", forKey: "registration.serverURL")
        let earlyClock = TestClock(end.addingTimeInterval(-1.5))
        let rewound = RegistrationManager(defaults: early, deviceSerial: Self.serial, now: { earlyClock.now })
        XCTAssertTrue(register(rewound, email: "ada@example.com", key: "AMP-FREE1-00001"))
        earlyClock.now = end.addingTimeInterval(-3)
        waitUntil(false, timeout: 2)
        XCTAssertEqual(rewound.tier, .freeFull)
        earlyClock.now = end
        waitUntil(rewound.tier == .free, timeout: 10)
        XCTAssertEqual(rewound.tier, .free)

        // The clock moved: each of the four signs is a look at it, and
        // while the month runs each has the windows drawn again, since the
        // days left are read off the clock.
        for (index, (center, name)) in [
            (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification),
            (NotificationCenter.default, Notification.Name.NSSystemClockDidChange),
            (NotificationCenter.default, Notification.Name.NSSystemTimeZoneDidChange),
            (NotificationCenter.default, Notification.Name.NSCalendarDayChanged),
        ].enumerated() {
            let scratch = try scratchDefaults("moved-\(index)")
            scratch.set("https://license.test", forKey: "registration.serverURL")
            let movedClock = TestClock(end.addingTimeInterval(-86_400 * 3))
            let moved = RegistrationManager(defaults: scratch, deviceSerial: Self.serial, now: { movedClock.now })
            XCTAssertTrue(register(moved, email: "ada@example.com", key: "AMP-FREE1-00001"))
            var redraws = 0
            let drawn = moved.objectWillChange.sink { redraws += 1 }
            defer { drawn.cancel() }

            movedClock.now = end.addingTimeInterval(-86_400 * 2)
            center.post(name: name, object: nil)
            waitUntil(redraws > 0)
            XCTAssertGreaterThan(redraws, 0, "\(name.rawValue): a day fewer is drawn")
            XCTAssertEqual(moved.tier, .freeFull, name.rawValue)

            movedClock.now = end
            center.post(name: name, object: nil)
            waitUntil(moved.tier == .free)
            XCTAssertEqual(moved.tier, .free, name.rawValue)
            XCTAssertTrue(moved.fullEndedNotice, name.rawValue)
        }
    }

    /// The moment is the server's to change (staff can move the day, or end
    /// the month), and each check brings it. Left out of an answer about
    /// the key held, it stays as it is; a paid key has none, and another
    /// key's is that key's own.
    func testEveryCheck_FollowsTheServersMoment() throws {
        let clock = TestClock(try XCTUnwrap(LicenseFacts.moment("2027-01-15T20:00:00Z")))
        LicenseServerStub.answer = { _ in (200, Self.freeKey(fullUntil: "2027-01-31T20:00:00Z")) }
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial, now: { clock.now })
        XCTAssertTrue(register(registration, email: "ada@example.com", key: "AMP-FREE1-00001"))
        XCTAssertEqual(registration.tier, .freeFull)
        func check(_ license: String) {
            let json = try? JSONSerialization.jsonObject(with: Data(#"{"valid":true,"license":\#(license)}"#.utf8))
            registration.applyVerification(json as? [String: Any] ?? [:], askedUnder: registration.registrationGeneration)
        }

        // Nothing said of the moment: the month goes on.
        check(Self.freeKey(fullUntil: nil))
        XCTAssertEqual(registration.fullUntil, LicenseFacts.moment("2027-01-31T20:00:00Z"))
        XCTAssertEqual(registration.tier, .freeFull)

        // Staff gave it longer.
        check(Self.freeKey(fullUntil: "2027-03-31T12:00:00Z"))
        XCTAssertEqual(registration.fullUntil, LicenseFacts.moment("2027-03-31T12:00:00Z"))
        XCTAssertEqual(registration.tier, .freeFull)

        // Staff ended it: over at this check, with the note.
        check(Self.freeKey(fullUntil: "2027-01-10T12:00:00Z"))
        XCTAssertEqual(registration.tier, .free)
        XCTAssertTrue(registration.fullEndedNotice)
        XCTAssertEqual(RegistrationManager(defaults: defaults, deviceSerial: Self.serial, now: { clock.now }).tier, .free)

        // And gave it back: the note is no longer true, and goes.
        check(Self.freeKey(fullUntil: "2027-02-28T12:00:00Z"))
        XCTAssertEqual(registration.tier, .freeFull)
        XCTAssertFalse(registration.fullEndedNotice)
        XCTAssertFalse(RegistrationManager(defaults: defaults, deviceSerial: Self.serial, now: { clock.now }).fullEndedNotice)

        // The server holds this Mac under another free key and names no
        // moment for it: the month of the key before is not this key's.
        check(Self.freeKey(fullUntil: nil, key: "AMP-FREE2-00002"))
        XCTAssertEqual(registration.licenseKey, "AMP-FREE2-00002")
        XCTAssertNil(registration.fullUntil)
        XCTAssertEqual(registration.tier, .free)
        XCTAssertFalse(registration.fullEndedNotice, "no day to name, so no note")
        check(Self.freeKey(fullUntil: "2027-02-28T12:00:00Z", key: "AMP-FREE2-00002"))
        XCTAssertEqual(registration.tier, .freeFull)

        // A bought key has no such month: everything, and no moment kept.
        check(#"{"license_key":"AMP-PAID1-00001","name":"Ada Lovelace","max_devices":5,"device_count":1,"is_trial":false,"full_until":"2027-02-28T12:00:00Z"}"#)
        XCTAssertEqual(registration.tier, .paid)
        XCTAssertNil(registration.fullUntil)
        XCTAssertNil(defaults.object(forKey: "registration.fullUntil"))
        XCTAssertFalse(registration.fullEndedNotice)
    }

    /// Off the key, the month is not this copy's: Deregister This Mac and a
    /// check that ends the registration both drop the moment, with no note
    /// (the copy has no license, which is what its window says), and the
    /// key registered again brings the moment back from the server, which
    /// keeps it with the license.
    func testOffTheKey_TheMonthIsNotThisCopys_AndRegisteringBringsItBack() throws {
        let clock = TestClock(try XCTUnwrap(LicenseFacts.moment("2027-01-15T20:00:00Z")))
        LicenseServerStub.answer = { _ in (200, Self.freeKey(fullUntil: "2027-01-31T20:00:00Z")) }
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial, now: { clock.now })
        XCTAssertTrue(register(registration, email: "ada@example.com", key: "AMP-FREE1-00001"))
        XCTAssertEqual(registration.tier, .freeFull)
        var tiers: [LicenseTier] = []
        let subscription = registration.tierPublisher.sink { tiers.append($0) }
        defer { subscription.cancel() }

        let deregistered = expectation(description: "deregistered")
        registration.deregister { _ in deregistered.fulfill() }
        wait(for: [deregistered], timeout: 5)
        XCTAssertNil(LicenseServerStub.calls.last?.body["reads_full_until"], "leaving a key starts no month")
        XCTAssertEqual(registration.tier, .unlicensed)
        XCTAssertNil(registration.fullUntil)
        XCTAssertFalse(registration.fullEndedNotice)
        XCTAssertNil(defaults.object(forKey: "registration.fullUntil"))

        XCTAssertTrue(register(registration, email: "ada@example.com", key: "AMP-FREE1-00001"))
        XCTAssertEqual(registration.tier, .freeFull)

        LicenseServerStub.answer = { _ in (200, #"{"valid":false}"#) }
        registration.verify()
        waitUntil(!registration.isRegistered)
        XCTAssertEqual(registration.tier, .unlicensed)
        XCTAssertNil(registration.fullUntil)
        XCTAssertFalse(registration.fullEndedNotice)
        XCTAssertEqual(registration.lastError, RegistrationManager.freeLapsedMessage)
        waitUntil(tiers.count == 4)
        XCTAssertEqual(tiers, [.freeFull, .unlicensed, .freeFull, .unlicensed],
                       "never by way of the plain free tier")

        // A new free license asked for from here: the key before makes
        // way, and its month with it.
        LicenseServerStub.answer = { _ in (200, Self.freeKey(fullUntil: "2027-01-31T20:00:00Z")) }
        XCTAssertTrue(register(registration, email: "ada@example.com", key: "AMP-FREE1-00001"))
        XCTAssertNotNil(registration.fullUntil)
        LicenseServerStub.answer = { _ in (200, #"{"product":"ampere","email":"ada@example.com","name":"Ada Lovelace","max_devices":1,"device_count":0,"is_trial":true,"status":"available"}"#) }
        XCTAssertTrue(requestFreeLicense(registration, name: "Ada Lovelace", email: "ada@example.com"))
        XCTAssertNil(registration.fullUntil)
        XCTAssertEqual(registration.tier, .unlicensed)
    }

    /// What the windows say of the month. Each names the two features and
    /// never "everything"; each that names the day says what comes after it
    /// and that the free license itself goes on; and none calls the month a
    /// trial or lets the license read as ending.
    func testTheMonthsWords_NameTheTwoFeatures_TheDay_AndWhatComesAfter() throws {
        let until = try XCTUnwrap(LicenseFacts.moment("2027-01-31T20:00:00Z"))
        let day = RegistrationManager.day(until, year: false)
        let dayAndYear = RegistrationManager.day(until, year: true)
        XCTAssertTrue(dayAndYear.contains("2027"), dayAndYear)
        XCTAssertFalse(day.contains("2027"), day)
        XCTAssertTrue(dayAndYear.contains(Calendar.autoupdatingCurrent.component(.day, from: until).description),
                      "the day the moment falls on here: \(dayAndYear)")

        XCTAssertEqual(RegistrationManager.fullDaysLeftWords(31), "31 days left")
        XCTAssertEqual(RegistrationManager.fullDaysLeftWords(2), "2 days left")
        XCTAssertEqual(RegistrationManager.fullDaysLeftWords(1), "last day")

        let line = RegistrationManager.fullRunningLine(until: until, daysLeft: 31)
        XCTAssertEqual(line, "Custom charge bounds and Keep Awake are included through \(dayAndYear) (31 days left).")
        let after = RegistrationManager.fullRunningExplanation(until: until)
        XCTAssertTrue(after.hasPrefix("After \(day), the charge bounds return to the default 40 to 60% and Keep Awake is locked."), after)
        XCTAssertTrue(after.contains("Your free license keeps running and never expires."), after)
        XCTAssertTrue(after.contains("buy a paid license at amperebattery.app"), after)
        XCTAssertEqual(RegistrationManager.fullEndedLine(until: until),
                       "Custom charge bounds and Keep Awake were included through \(dayAndYear).")

        // The panel's row: the day alone until the last week, then the
        // days too; and what the day changes, always.
        XCTAssertEqual(IncludedMonthRow.title, "Custom Charge Bounds and Keep Awake")
        XCTAssertEqual(IncludedMonthRow.included(until: until), "Included with your free license through \(day).")
        XCTAssertNil(IncludedMonthRow.counted(8))
        XCTAssertEqual(IncludedMonthRow.counted(7), "7 days left.")
        XCTAssertEqual(IncludedMonthRow.counted(2), "2 days left.")
        XCTAssertEqual(IncludedMonthRow.counted(1), "Last day.")
        XCTAssertEqual(IncludedMonthRow.after, "After that, the charge bounds return to 40 to 60% and Keep Awake is locked.")
        XCTAssertEqual(IncludedMonthEndedNote.title, "Custom Charge Bounds and Keep Awake Are Locked")
        let note = IncludedMonthEndedNote.text(until: until)
        XCTAssertTrue(note.contains("through \(day)."), note)
        XCTAssertTrue(note.contains("The charge bounds are back to the default 40 to 60%."), note)
        XCTAssertTrue(note.hasSuffix("Your free license keeps running."), note)

        // The settings window's License row: the day, and what the two
        // need after it.
        XCTAssertEqual(SettingsView.freeMonthCaption(holder: "Ada")(until),
                       "Registered to Ada. Custom charge bounds and Keep Awake are included through \(day), and need a paid license after that.")

        // Before registering: the month is the license's first, said with
        // what stays for good and what needs a paid license.
        let before = RegistrationManager.unregisteredMonthExplanation
        XCTAssertTrue(before.hasPrefix("For its first month, the free license includes custom charge bounds and Keep Awake."), before)
        XCTAssertTrue(before.contains("keeps running in the default 40 to 60% charge range"), before)
        XCTAssertTrue(RegistrationManager.unregisteredExplanation.contains("never expiring"))

        for words in [line, after, RegistrationManager.fullEndedLine(until: until), before, note,
                      IncludedMonthRow.included(until: until), IncludedMonthRow.after,
                      IncludedMonthRow.title, IncludedMonthEndedNote.title] {
            for wrong in ["trial", "Trial", "full features", "everything", "license ends", "license expires"] {
                XCTAssertFalse(words.contains(wrong), "\(wrong): \(words)")
            }
        }
        // The two are named wherever the month is spoken of: in each line
        // of the window, and in the title over each of the panel's texts.
        for words in [line, before, IncludedMonthRow.title, IncludedMonthEndedNote.title,
                      RegistrationManager.fullEndedLine(until: until)] {
            XCTAssertTrue(words.localizedCaseInsensitiveContains("custom charge bounds and keep awake"), words)
        }
    }

    /// The registration window, drawn: the form of an unregistered copy has
    /// a paragraph for the month; the registered window gains one line for
    /// it, while it runs and once it is over. None of it widens the window.
    func testTheRegistrationWindow_ShowsTheMonth() throws {
        let until = try XCTUnwrap(LicenseFacts.moment("2027-01-31T20:00:00Z"))
        let end = RegistrationManager.fullEnd(for: until)
        let clock = TestClock(end.addingTimeInterval(-86_400 * 20))

        // The form: what a license is for, then what the free one gives.
        let fresh = RegistrationManager(defaults: try scratchDefaults("fresh"), deviceSerial: Self.serial, now: { clock.now })
        let form = NSHostingView(rootView: RegistrationView(registration: fresh) {}).fittingSize
        XCTAssertEqual(form.width, 500)
        XCTAssertGreaterThan(form.height, 250, "two paragraphs, three fields and the buttons")

        // Registered to a free license with no month named, then inside
        // its month, then past it.
        LicenseServerStub.answer = { _ in (200, Self.freeKey(fullUntil: nil)) }
        let registration = RegistrationManager(defaults: defaults, deviceSerial: Self.serial, now: { clock.now })
        XCTAssertTrue(register(registration, email: "ada@example.com", key: "AMP-FREE1-00001"))
        let window = NSHostingView(rootView: RegistrationView(registration: registration) {})
        let plain = window.fittingSize
        XCTAssertEqual(plain.width, 500)

        registration.applyVerification(["valid": true, "license": ["license_key": "AMP-FREE1-00001", "name": "Ada Lovelace", "max_devices": 1, "device_count": 1, "is_trial": true, "full_until": "2027-01-31T20:00:00Z"]],
                                       askedUnder: registration.registrationGeneration)
        XCTAssertEqual(registration.tier, .freeFull)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        let running = window.fittingSize
        XCTAssertEqual(running.width, 500)
        // One more line of 12 point text and the window's 10 points
        // between rows, or two lines where the day's name is a long one;
        // the account beneath it is as long as the plain one, within a line.
        XCTAssertGreaterThan(running.height, plain.height + 20)
        XCTAssertLessThan(running.height, plain.height + 60)

        clock.now = end
        registration.settleTier()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertEqual(registration.tier, .free)
        let over = window.fittingSize
        XCTAssertEqual(over.width, 500)
        XCTAssertEqual(over.height - plain.height, 25, accuracy: 4, "one line: that the two were included, and through which day")

        // The note is the panel's; dismissing it leaves the window's line.
        registration.dismissFullEndedNotice()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertEqual(window.fittingSize.height, over.height, accuracy: 1)
    }

    // MARK: Helpers

    /// A clock the test moves: what a RegistrationManager reads the first
    /// month against in place of the Mac's own.
    private final class TestClock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    /// The register call's answer for a free license's key, or the key a
    /// verify answer wraps: with the moment its first month ends, or with
    /// nothing said of it.
    private static func freeKey(fullUntil: String?, key: String = "AMP-FREE1-00001", name: String = "Ada Lovelace") -> String {
        let month = fullUntil.map { #","full_until":"\#($0)""# } ?? ""
        return #"{"license_key":"\#(key)","product":"ampere","email":"ada@example.com","name":"\#(name)","device_serial":"C02TEST12345","max_devices":1,"device_count":1,"is_trial":true,"status":"active"\#(month)}"#
    }

    /// Whether a call told the server that this build reads the first
    /// month's end, as the JSON boolean the server takes: a word, or a
    /// number, in its place is refused there.
    private func saysItReadsTheMonthsEnd(_ call: LicenseServerStub.Call?) -> Bool {
        guard let said = call?.body["reads_full_until"] as? NSNumber else { return false }
        return CFGetTypeID(said) == CFBooleanGetTypeID() && said.boolValue
    }

    /// Another scratch preferences file in the test's own folder, for a
    /// second copy that shares nothing with the first.
    private func scratchDefaults(_ name: String) throws -> UserDefaults {
        try XCTUnwrap(UserDefaults(suiteName: folder.appendingPathComponent(name).path))
    }

    /// Asks for a free license and waits for the answer, which arrives on
    /// the main queue.
    private func requestFreeLicense(_ registration: RegistrationManager, name: String, email: String) -> Bool {
        let answered = expectation(description: "free license answered")
        var result = false
        registration.requestFreeLicense(name: name, email: email) { mailed in
            result = mailed
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)
        return result
    }

    private func facts(_ json: String) throws -> LicenseFacts {
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        return LicenseFacts(license: try XCTUnwrap(object as? [String: Any]))
    }

    /// Registers and waits for the answer, which arrives on the main queue.
    private func register(_ registration: RegistrationManager, email: String, key: String) -> Bool {
        let answered = expectation(description: "register answered")
        var result = false
        registration.register(email: email, key: key) { registered in
            result = registered
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)
        return result
    }

    /// Verify has no completion: its answer lands on the main queue and
    /// shows only in the published state, so the run loop turns until it does.
    private func waitUntil(_ condition: @autoclosure () -> Bool, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }
}

/// Answers the registration client in-process, for calls to license.test
/// only. Each call is recorded with its JSON body.
final class LicenseServerStub: URLProtocol {
    struct Call {
        let path: String
        let body: [String: Any]
    }

    private static let lock = NSLock()
    private static var _answer: (String) -> (Int, String) = { _ in (500, #""No answer was set""#) }
    private static var _calls: [Call] = []

    static var answer: (String) -> (Int, String) {
        get { lock.withLock { _answer } }
        set { lock.withLock { _answer = newValue } }
    }

    static var calls: [Call] { lock.withLock { _calls } }

    static func reset() {
        lock.withLock {
            _answer = { _ in (500, #""No answer was set""#) }
            _calls = []
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "license.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let body = Self.bodyData(of: request)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        Self.lock.withLock { Self._calls.append(Call(path: url.path, body: body)) }
        let (status, text) = Self.answer(url.path)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URLSession hands a protocol the body as a stream, not as httpBody.
    private static func bodyData(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
