import XCTest
import CryptoKit
@testable import Ampere

/// A click on Update installs the release the feed names at the click, not
/// the one this copy remembers from its last check.
///
/// The remembered offer can be a day old. On 2027-01-01 a copy on 0.0.73
/// installed 0.0.74 hours after 0.0.75 was out, because the button installed
/// what an earlier check had found; five minutes after it relaunched, the
/// copy was offered 0.0.75.
///
/// The monitor here is never started, and its updater talks to updates.test,
/// an address that exists nowhere: a URLProtocol stub serves the cask and
/// the DMGs, so a call the stub missed fails instead of reaching GitHub.
/// Every attempt ends at the checksum at the latest. The stub's DMG is a few
/// bytes of text, and the cask is given a checksum those bytes do not have,
/// so nothing is ever mounted or swapped.
final class UpdateInstallTests: XCTestCase {

    private var folder: URL!

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ampere-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        UpdateFeedStub.reset()
        URLProtocol.registerClass(UpdateFeedStub.self)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(UpdateFeedStub.self)
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: The release installed

    func testTheClickInstallsWhatTheFeedNamesNow_NotTheOfferItRemembers() {
        // The remembered offer carries the checksum the download below
        // really has, so an updater that still installed the remembered
        // offer would get past the checksum with it.
        let remembered = UpdateFeedStub.update("0.0.74", sha: UpdateFeedStub.dmgSHA)
        UpdateFeedStub.answer = { path in
            path == UpdateFeedStub.feedPath
                ? .text(200, UpdateFeedStub.cask(version: "0.0.75"))
                : .bytes(UpdateFeedStub.dmg)
        }
        let monitor = monitor(installed: "0.0.73")
        monitor.updateAvailable = remembered

        monitor.installUpdate()
        XCTAssertEqual(monitor.updateState, .downloading(0), "the footer shows the download from the click on")
        waitUntil(self.failure(of: monitor) != nil)

        XCTAssertEqual(UpdateFeedStub.calls.map(\.path), [UpdateFeedStub.feedPath, "/v0.0.75/Ampere.dmg"],
                       "the feed is asked first, and the release it names is the one downloaded")
        XCTAssertEqual(UpdateFeedStub.calls.first?.pastCache, true,
                       "a cask cached before the release came out must not answer the click")
        XCTAssertEqual(monitor.updateAvailable, UpdateFeedStub.update("0.0.75", sha: UpdateFeedStub.otherSHA),
                       "the button now names the release being installed")
        XCTAssertEqual(failure(of: monitor)?.hasPrefix("Checksum mismatch"), true,
                       "the download is held to the checksum the feed gave with it: \(failure(of: monitor) ?? "")")
    }

    func testTheSameReleaseStillCurrent_IsDownloaded_AndASecondClickAddsNothing() {
        let remembered = UpdateFeedStub.update("0.0.74", sha: UpdateFeedStub.otherSHA)
        UpdateFeedStub.answer = { path in
            path == UpdateFeedStub.feedPath
                ? .text(200, UpdateFeedStub.cask(version: "0.0.74"))
                : .bytes(UpdateFeedStub.dmg)
        }
        let monitor = monitor(installed: "0.0.73")
        monitor.updateAvailable = remembered

        monitor.installUpdate()
        monitor.installUpdate()
        waitUntil(self.failure(of: monitor) != nil)

        XCTAssertEqual(UpdateFeedStub.calls.map(\.path), [UpdateFeedStub.feedPath, "/v0.0.74/Ampere.dmg"])
        XCTAssertEqual(monitor.updateAvailable, remembered)
        XCTAssertEqual(failure(of: monitor)?.hasPrefix("Checksum mismatch"), true)
    }

    /// The same version published again with another DMG: the remembered
    /// checksum belongs to a file that is no longer served.
    func testAReleasePublishedAgain_IsHeldToItsNewChecksum() {
        let remembered = UpdateFeedStub.update("0.0.75", sha: UpdateFeedStub.dmgSHA)
        UpdateFeedStub.answer = { path in
            path == UpdateFeedStub.feedPath
                ? .text(200, UpdateFeedStub.cask(version: "0.0.75"))
                : .bytes(UpdateFeedStub.dmg)
        }
        let monitor = monitor(installed: "0.0.74")
        monitor.updateAvailable = remembered

        monitor.installUpdate()
        waitUntil(self.failure(of: monitor) != nil)

        XCTAssertEqual(monitor.updateAvailable?.sha256, UpdateFeedStub.otherSHA)
        XCTAssertEqual(failure(of: monitor)?.hasPrefix("Checksum mismatch"), true)
    }

    // MARK: Nothing to install

    /// The remembered offer is the one thing known to be possibly out of
    /// date, so it is not fallen back on.
    func testAFeedThatCannotBeReached_InstallsNothing_AndKeepsTheButton() {
        let remembered = UpdateFeedStub.update("0.0.74", sha: UpdateFeedStub.dmgSHA)
        UpdateFeedStub.answer = { _ in .offline }
        let monitor = monitor(installed: "0.0.73")
        monitor.updateAvailable = remembered

        monitor.installUpdate()
        waitUntil(self.failure(of: monitor) != nil)

        XCTAssertEqual(UpdateFeedStub.calls.map(\.path), [UpdateFeedStub.feedPath], "nothing is downloaded")
        XCTAssertEqual(failure(of: monitor), URLError(.notConnectedToInternet).localizedDescription)
        XCTAssertEqual(monitor.updateAvailable, remembered, "the button stays, for another try")
    }

    func testAFeedThatCannotBeRead_InstallsNothing() {
        UpdateFeedStub.answer = { _ in .text(404, "404: Not Found") }
        let monitor = monitor(installed: "0.0.73")
        monitor.updateAvailable = UpdateFeedStub.update("0.0.74", sha: UpdateFeedStub.dmgSHA)

        monitor.installUpdate()
        waitUntil(self.failure(of: monitor) != nil)

        XCTAssertEqual(UpdateFeedStub.calls.map(\.path), [UpdateFeedStub.feedPath])
        XCTAssertEqual(failure(of: monitor), "Couldn't read the update feed")
    }

    func testAReleaseWithdrawnSinceTheCheck_EndsAsUpToDate() {
        UpdateFeedStub.answer = { _ in .text(200, UpdateFeedStub.cask(version: "0.0.73")) }
        let monitor = monitor(installed: "0.0.73")
        monitor.updateAvailable = UpdateFeedStub.update("0.0.74", sha: UpdateFeedStub.dmgSHA)

        monitor.installUpdate()
        waitUntil(monitor.updateAvailable == nil)

        XCTAssertNil(monitor.updateAvailable, "the button goes")
        XCTAssertEqual(monitor.updateState, .idle)
        XCTAssertEqual(monitor.manualUpdateCheck, .upToDate, "and the footer says why")
        XCTAssertEqual(UpdateFeedStub.calls.map(\.path), [UpdateFeedStub.feedPath])
    }

    func testAReleaseThatNowNeedsANewerMacOS_IsNotInstalled_AndTheFooterSaysSo() {
        UpdateFeedStub.answer = { _ in
            .text(200, UpdateFeedStub.cask(version: "0.0.75", macos: "depends_on macos: :tahoe"))
        }
        let monitor = monitor(installed: "0.0.73", macOS: "15.7.4")
        monitor.updateAvailable = UpdateFeedStub.update("0.0.74", sha: UpdateFeedStub.dmgSHA)

        monitor.installUpdate()
        waitUntil(monitor.updateAvailable == nil)

        XCTAssertNil(monitor.updateAvailable)
        XCTAssertEqual(monitor.updateState, .idle)
        XCTAssertEqual(monitor.manualUpdateCheck, .needsNewerMacOS(update: "0.0.75", macOS: "26"))
        XCTAssertEqual(UpdateFeedStub.calls.map(\.path), [UpdateFeedStub.feedPath])
    }

    // MARK: Cancel

    /// Cancelled while the feed is being asked: whatever the feed then
    /// answers belongs to an attempt that is over. The next click is an
    /// attempt of its own and runs its course.
    func testCancelledWhileTheFeedIsAsked_DownloadsNothing_AndTheNextClickStartsOver() {
        let remembered = UpdateFeedStub.update("0.0.74", sha: UpdateFeedStub.dmgSHA)
        UpdateFeedStub.answer = { path in
            path == UpdateFeedStub.feedPath
                ? .text(200, UpdateFeedStub.cask(version: "0.0.75"))
                : .bytes(UpdateFeedStub.dmg)
        }
        let monitor = monitor(installed: "0.0.73")
        monitor.updateAvailable = remembered

        monitor.installUpdate()
        monitor.cancelUpdate()
        XCTAssertEqual(monitor.updateState, .idle, "the Update button is back at once")
        turn(0.5)
        XCTAssertEqual(monitor.updateState, .idle)
        XCTAssertEqual(monitor.updateAvailable, remembered, "the cancelled attempt's answer changed nothing")
        XCTAssertFalse(UpdateFeedStub.calls.contains { $0.path.hasSuffix("Ampere.dmg") }, "nothing was downloaded")

        let asked = UpdateFeedStub.calls.count
        monitor.installUpdate()
        waitUntil(self.failure(of: monitor) != nil)
        XCTAssertEqual(UpdateFeedStub.calls.dropFirst(asked).map(\.path), [UpdateFeedStub.feedPath, "/v0.0.75/Ampere.dmg"])
        XCTAssertEqual(monitor.updateAvailable?.version, "0.0.75")
    }

    // MARK: Before anything is asked

    func testACopyThatIsNotAnAppBundle_FailsBeforeAskingAnything() {
        let monitor = monitor(installed: "0.0.73", bundle: "Ampere")
        monitor.updateAvailable = UpdateFeedStub.update("0.0.74", sha: UpdateFeedStub.dmgSHA)

        monitor.installUpdate()

        XCTAssertEqual(monitor.updateState, .failed("Not running from an app bundle"))
        turn(0.2)
        XCTAssertTrue(UpdateFeedStub.calls.isEmpty)
    }

    func testWithNothingOffered_AClickDoesNothing() {
        let monitor = monitor(installed: "0.0.73")

        monitor.installUpdate()

        XCTAssertEqual(monitor.updateState, .idle)
        turn(0.2)
        XCTAssertTrue(UpdateFeedStub.calls.isEmpty)
    }

    // MARK: Helpers

    /// A monitor that is never started, whose updater reads the test's feed
    /// and would replace a bundle in the test's own folder.
    private func monitor(installed: String, macOS: String = "27.3.1", bundle: String = "Ampere.app") -> BatteryMonitor {
        var io = BatteryMonitor.IO()
        io.battery = { XCTFail("battery read by the updater"); return nil }
        io.writeHelper = { _ in XCTFail("helper write by the updater"); return false }
        io.installHelper = { XCTFail("helper install by the updater"); return false }
        io.runAsAdmin = { _ in XCTFail("administrator command by the updater"); return .failed }
        io.updateFeed = UpdateFeedStub.feed
        io.installedVersion = { installed }
        io.runningMacOS = { macOS }
        let bundleURL = folder.appendingPathComponent(bundle)
        io.appBundleURL = { bundleURL }
        return BatteryMonitor(license: .paid, defaults: MemoryBatteryPreferences(), io: io, startMonitoring: false)
    }

    private func failure(of monitor: BatteryMonitor) -> String? {
        if case .failed(let message) = monitor.updateState { return message }
        return nil
    }

    private func turn(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func waitUntil(_ condition: @autoclosure () -> Bool, timeout: TimeInterval = 10) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }
}

/// Serves the updater in-process, for calls to updates.test only: the cask
/// at `feedPath`, and a DMG under each version's own path. Every call is
/// recorded with whether it went past the app's URL cache.
final class UpdateFeedStub: URLProtocol {
    struct Call: Equatable {
        let path: String
        let pastCache: Bool
    }

    enum Answer {
        case text(Int, String)
        case bytes(Data)
        /// The request fails the way it does with no connection.
        case offline
    }

    static let feedPath = "/ampere.rb"
    static let feed = URL(string: "https://updates.test\(feedPath)")!
    /// What every DMG path serves: not a disk image, so an attempt that
    /// got past the checksum would stop at mounting it.
    static let dmg = Data("not a disk image".utf8)
    static let dmgSHA = SHA256.hash(data: dmg).map { String(format: "%02x", $0) }.joined()
    /// A well-formed checksum that `dmg` does not have.
    static let otherSHA = String(repeating: "ab", count: 32)

    /// The cask as the tap has it, for `version`, with `otherSHA`.
    static func cask(version: String, macos: String = "depends_on macos: :sequoia") -> String {
        """
        cask "ampere" do
          version "\(version)"
          sha256 "\(otherSHA)"

          url "https://updates.test/v#{version}/Ampere.dmg"
          name "Ampere"
          desc "Menu bar app for monitoring battery status and controlling charging"
          homepage "https://amperebattery.app/"

          depends_on arch: :arm64
          \(macos)

          app "Ampere.app"
        end
        """
    }

    /// What `cask(version:)` parses to, or with another checksum the offer
    /// a copy remembers from an earlier check.
    static func update(_ version: String, sha: String, minimumMacOS: String? = "15") -> AvailableUpdate {
        AvailableUpdate(version: version, dmgURL: URL(string: "https://updates.test/v\(version)/Ampere.dmg")!,
                        sha256: sha, minimumMacOS: minimumMacOS)
    }

    private static let lock = NSLock()
    private static var _answer: (String) -> Answer = { _ in .text(500, "No answer was set") }
    private static var _calls: [Call] = []

    static var answer: (String) -> Answer {
        get { lock.withLock { _answer } }
        set { lock.withLock { _answer = newValue } }
    }

    static var calls: [Call] { lock.withLock { _calls } }

    static func reset() {
        lock.withLock {
            _answer = { _ in .text(500, "No answer was set") }
            _calls = []
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "updates.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let pastCache = request.cachePolicy == .reloadIgnoringLocalCacheData
        Self.lock.withLock { Self._calls.append(Call(path: url.path, pastCache: pastCache)) }
        switch Self.answer(url.path) {
        case .offline:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        case .text(let status, let text):
            respond(url, status: status, body: Data(text.utf8))
        case .bytes(let data):
            respond(url, status: 200, body: data)
        }
    }

    override func stopLoading() {}

    private func respond(_ url: URL, status: Int, body: Data) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
