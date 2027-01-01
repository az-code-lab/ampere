import Foundation
import Shared
import AppKit
import CryptoKit

/// A newer release advertised by the Homebrew cask: the version plus
/// everything needed to fetch and verify its DMG.
struct AvailableUpdate: Equatable {
    let version: String
    let dmgURL: URL
    /// Lowercased hex SHA-256 of the DMG, as published in the cask.
    let sha256: String
    /// Oldest macOS the cask says the release runs on, as a major version
    /// ("26"), from its `depends_on macos:` line. Nil when the cask states no
    /// minimum, or names a release this build has no number for.
    let minimumMacOS: String?
}

/// Lifecycle of a click-to-update install. `failed` keeps the update button
/// visible so the user can retry (or fall back to `brew upgrade`).
enum UpdateState: Equatable {
    case idle
    /// Fraction 0...1 of the download; 0 from the click on, while the feed
    /// is asked which release is current.
    case downloading(Double)
    case installing
    case failed(String)
}

private struct UpdateError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Thrown when the two-rename fallback fails AND the rollback rename fails,
/// i.e. no bundle sits at the live path anymore. Distinguished from
/// UpdateError so the staging cleanup knows to leave the hidden copies on
/// disk — they are the only intact bits left to recover from.
private struct UnrecoverableSwapError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// MARK: - Self-Update

extension BatteryMonitor {

    /// Parse the Homebrew cask source for everything the self-updater needs.
    /// Returns nil unless all three fields are present and well-formed — a
    /// partially-parsed cask must never drive an install.
    /// Internal (not private) so the parsing rules can be pinned by tests.
    static func parseCask(_ content: String) -> AvailableUpdate? {
        guard let version = firstCapture(#"\bversion\s+"([^"]+)""#, in: content),
              let sha = firstCapture(#"\bsha256\s+"([0-9a-fA-F]{64})""#, in: content),
              let urlTemplate = firstCapture(#"\burl\s+"([^"]+)""#, in: content)
        else { return nil }
        let urlString = urlTemplate.replacingOccurrences(of: "#{version}", with: version)
        guard let url = URL(string: urlString), url.scheme == "https" else { return nil }
        return AvailableUpdate(version: version, dmgURL: url, sha256: sha.lowercased(),
                               minimumMacOS: minimumMacOS(inCask: content))
    }

    /// Homebrew's names for macOS releases, with their major versions. A cask
    /// can only name a release, never a number.
    private static let homebrewMacOSReleases = [
        "sonoma": "14", "sequoia": "15", "tahoe": "26", "golden_gate": "27",
    ]

    /// The minimum macOS a cask's `depends_on macos:` line asks for, as a
    /// major version. Homebrew reads a bare release name as "this or later",
    /// so `:tahoe` and the older spelling `">= :tahoe"` both give "26".
    /// Nil for no such line, for a line that is not a minimum (a list of
    /// releases, `"<= :…"`), and for a release name this build has no number
    /// for. The last case cannot be decided here and is deliberately not
    /// treated as a refusal: a name this build has never heard of may well
    /// be the macOS it is running on, and refusing would leave that Mac with
    /// no way to update. The downloaded bundle's own minimum still decides
    /// before anything is installed (see `launchBlocker`).
    /// Internal (not private) so the parsing rules can be pinned by tests.
    static func minimumMacOS(inCask content: String) -> String? {
        guard let name = firstCapture(#"(?m)^\s*depends_on\s+macos:\s*(?:">=\s*)?:([a-z_]+)"?\s*(?:#.*)?$"#, in: content)
        else { return nil }
        return homebrewMacOSReleases[name]
    }

    /// The macOS an update needs when this Mac runs something older, nil when
    /// the update can be offered. `running` is a dotted version ("15.7.4").
    /// Internal (not private) so the rule can be pinned by tests.
    static func macOSNeeded(for update: AvailableUpdate, running: String) -> String? {
        guard let minimum = update.minimumMacOS, isNewerVersion(minimum, than: running) else { return nil }
        return minimum
    }

    /// Why a bundle whose Info.plist declares `minimumSystemVersion`
    /// (LSMinimumSystemVersion) must not replace the running app on a Mac
    /// running `running`, or nil when it can launch there. An absent key
    /// declares no minimum. A value that does not parse blocks the install:
    /// swapping in an app that macOS then refuses to open would leave the
    /// Mac without Ampere, so an unreadable answer counts as "no".
    /// Internal (not private) so the rule can be pinned by tests.
    static func launchBlocker(minimumSystemVersion: String?, running: String) -> String? {
        guard let minimum = minimumSystemVersion else { return nil }
        guard parseDottedVersion(minimum) != nil else {
            return "Couldn't read which macOS the new version needs (\(minimum))"
        }
        guard isNewerVersion(minimum, than: running) else { return nil }
        return "The new version needs macOS \(minimum) or later, and this Mac runs macOS \(running)"
    }

    /// Ask the tap which release is current: the cask's source, parsed. The
    /// answer arrives on the main queue. `ignoringCache` goes past the app's
    /// own URL cache, which can hold the cask for the five minutes it is
    /// served with: a clicked check and a click on Update are about now.
    @discardableResult
    func fetchCask(ignoringCache: Bool,
                   completion: @escaping (Result<AvailableUpdate, Error>) -> Void) -> URLSessionTask {
        var request = URLRequest(url: io.updateFeed)
        if ignoringCache { request.cachePolicy = .reloadIgnoringLocalCacheData }
        let task = URLSession.shared.dataTask(with: request) { data, _, error in
            let result: Result<AvailableUpdate, Error>
            if let error {
                result = .failure(error)
            } else if let data, let content = String(data: data, encoding: .utf8),
                      let update = Self.parseCask(content) {
                result = .success(update)
            } else {
                result = .failure(UpdateError("Couldn't read the update feed"))
            }
            DispatchQueue.main.async { completion(result) }
        }
        task.resume()
        return task
    }

    /// Install the current release: ask the feed which one that is, download
    /// its DMG, verify it (SHA-256 from the cask, code signature, Team ID
    /// matching the running app, a minimum macOS this Mac meets), swap the
    /// app bundle in place, and relaunch. The relaunch goes through
    /// `NSApp.terminate`, i.e. the same quit path as a normal exit: SMC
    /// overrides are restored on the way down, and the relaunched copy
    /// restores persisted state.
    ///
    /// The feed is asked again because what the button offers is what the
    /// last check found, and that check can be a day old. Installing the
    /// remembered offer is how a copy moved from 0.0.73 to 0.0.74 hours
    /// after 0.0.75 was out, to be offered 0.0.75 five minutes after it
    /// relaunched. The remembered offer only puts the button there; what
    /// is installed is what the feed names at the click. A feed that cannot
    /// be read installs nothing: the remembered offer is not fallen back on,
    /// since it is the one thing known to be possibly out of date.
    func installUpdate() {
        switch updateState {
        case .downloading, .installing: return  // already running
        case .idle, .failed: break
        }
        guard updateAvailable != nil else { return }
        let appBundleURL = io.appBundleURL()
        // Dev builds (`swift build` bare executable) have no bundle to swap.
        // Reachable there: a dev build sitting exactly on a release tag gets
        // a parseable "vX.Y.Z" from `git describe`, so an older tag can be
        // offered an update — this guard turns the click into a clear error
        // instead of attempting to swap a bare executable.
        guard appBundleURL.pathExtension == "app" else {
            updateState = .failed("Not running from an app bundle")
            return
        }

        // The question to the feed is the first stretch of the download as
        // the footer shows it: it has the same progress text and the same
        // cancel button.
        updateState = .downloading(0)
        updateAttempt &+= 1
        let attempt = updateAttempt
        updateDownloadTask = fetchCask(ignoringCache: true) { [weak self] result in
            // Cancelled since: the answer is for an attempt that is over.
            guard let self, attempt == self.updateAttempt else { return }
            switch result {
            case .failure(let error):
                self.failUpdate(error, attempt: attempt)
            case .success(let update):
                // Anything but a release to install ends the attempt here,
                // and the footer says which it is: the release was
                // withdrawn, or it now needs a newer macOS than this Mac
                // runs.
                guard self.settleOffer(update, answering: true) == .available else { return }
                self.download(update, replacing: appBundleURL, attempt: attempt)
            }
        }
    }

    /// Download `update`'s DMG and hand it on to be verified and installed.
    private func download(_ update: AvailableUpdate, replacing appBundleURL: URL, attempt: Int) {
        AmpereLog.app("Ampere: Update %@ — downloading %@", update.version, update.dmgURL.absoluteString)
        let task = URLSession.shared.downloadTask(with: update.dmgURL) { [weak self] tempURL, response, error in
            guard let self else { return }
            // URLSession deletes tempURL when this handler returns — claim
            // the file synchronously, then do the slow verify/install work
            // off the session's queue.
            do {
                if let error { throw error }
                if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
                    throw UpdateError("Download failed (HTTP \(http.statusCode))")
                }
                guard let tempURL else { throw UpdateError("Download produced no file") }
                let fm = FileManager.default
                let workDir = URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("ampere-update-\(ProcessInfo.processInfo.processIdentifier)")
                try? fm.removeItem(at: workDir)
                try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
                let dmgURL = workDir.appendingPathComponent("Ampere.dmg")
                do {
                    try fm.moveItem(at: tempURL, to: dmgURL)
                } catch {
                    // The workDir name is PID-scoped, so a later run would
                    // never reclaim it — clean up before bailing.
                    try? fm.removeItem(at: workDir)
                    throw error
                }
                DispatchQueue.main.async {
                    // Cancelled between the download's last byte and here:
                    // the Update button is back, so nothing is installed.
                    guard attempt == self.updateAttempt else {
                        try? fm.removeItem(at: workDir)
                        return
                    }
                    self.updateState = .installing
                    DispatchQueue.global(qos: .userInitiated).async {
                        self.verifyAndInstall(update: update, dmgURL: dmgURL, workDir: workDir,
                                              appBundleURL: appBundleURL, attempt: attempt)
                    }
                }
            } catch {
                // A user-initiated cancel is not a failure — cancelUpdate
                // already reset the state; don't overwrite it with .failed.
                if (error as? URLError)?.code == .cancelled { return }
                self.failUpdate(error, attempt: attempt)
            }
        }
        updateProgressObservation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            let fraction = progress.fractionCompleted
            DispatchQueue.main.async {
                // The `case .downloading` guard also keeps a late KVO event
                // from clobbering .installing/.failed, and the attempt one
                // from a cancelled download moving the next one's progress.
                // Quantize to whole percents: raw KVO fires per received
                // chunk, and every updateState write fans out through
                // objectWillChange to the menu bar icon and a SwiftUI diff.
                guard let self, attempt == self.updateAttempt,
                      case .downloading(let previous) = self.updateState,
                      Int(fraction * 100) != Int(previous * 100) else { return }
                self.updateState = .downloading(fraction)
            }
        }
        updateDownloadTask = task
        task.resume()
    }

    /// Report a failed attempt, unless it was cancelled since: a cancelled
    /// attempt has nothing to report, and the Update button is already back.
    private func failUpdate(_ error: Error, attempt: Int) {
        let message = (error as? UpdateError)?.message ?? error.localizedDescription
        DispatchQueue.main.async {
            guard attempt == self.updateAttempt else { return }
            AmpereLog.app("Ampere: Update failed: %@", message)
            self.updateState = .failed(message)
        }
    }

    /// Blocking verify + install, run on a background queue.
    private func verifyAndInstall(update: AvailableUpdate, dmgURL: URL, workDir: URL, appBundleURL: URL,
                                  attempt: Int) {
        let fm = FileManager.default
        // Declared before the mount so LIFO defer order detaches the DMG
        // before deleting the directory that contains it.
        defer { try? fm.removeItem(at: workDir) }
        do {
            // 1. The DMG must be byte-identical to what release.sh published
            //    to the cask.
            let digest = try Self.sha256OfFile(at: dmgURL)
            guard digest == update.sha256 else {
                throw UpdateError("Checksum mismatch — download doesn't match the published release")
            }

            // 2. Mount and locate the new bundle.
            let mountPoint = try Self.attachDMG(at: dmgURL)
            defer { Self.detachDMG(mountPoint) }
            let newApp = try Self.locateApp(named: appBundleURL.lastPathComponent, in: mountPoint)

            // 3. The new bundle must carry an intact signature from the same
            //    team as the running app.
            try Self.verifyCodeSignature(newApp: newApp, currentApp: appBundleURL)

            // 4. The new bundle must be able to open on this Mac. The cask's
            //    macOS requirement already keeps such a release from being
            //    offered, but only for release names this build knows; the
            //    bundle's own declared minimum is the authority. Without
            //    this, the swap below would replace a working app with one
            //    macOS refuses to launch.
            guard let info = NSDictionary(contentsOf: newApp.appendingPathComponent("Contents/Info.plist")) else {
                throw UpdateError("Couldn't read the new version's Info.plist")
            }
            if let blocker = Self.launchBlocker(
                minimumSystemVersion: info["LSMinimumSystemVersion"] as? String,
                running: io.runningMacOS()) {
                throw UpdateError(blocker)
            }

            // 5. Stage a copy next to the destination (same volume), then
            //    swap it with the live bundle. renamex_np(RENAME_SWAP)
            //    exchanges the two paths atomically — at no instant is
            //    Ampere.app missing from disk. Volumes without swap support
            //    fall back to two renames; only that path has a (tiny)
            //    window, and a rollback failure there is surfaced rather
            //    than swallowed. The running executable's inode stays alive
            //    unlinked-but-open, so removing the old bundle is safe.
            //    Failure paths remove the staged copy — a hidden bundle
            //    must not outlive a failed install (except after a failed
            //    rollback, where the hidden copies are the only intact
            //    bits left to recover from).
            let appName = appBundleURL.lastPathComponent
            let destDir = appBundleURL.deletingLastPathComponent()
            let staged = destDir.appendingPathComponent(".\(appName).update-staged")
            let old = destDir.appendingPathComponent(".\(appName).update-old")
            try? fm.removeItem(at: staged)
            try? fm.removeItem(at: old)
            do {
                // ditto preserves signatures, xattrs, and permissions exactly.
                try Self.runChecked("/usr/bin/ditto", [newApp.path, staged.path],
                                    failure: "Couldn't stage the new version in \(destDir.path)")
                try Self.swapIntoPlace(staged: staged, live: appBundleURL, old: old)
            } catch {
                if !(error is UnrecoverableSwapError) {
                    try? fm.removeItem(at: staged)
                }
                throw error
            }
            // The bundle is verified; strip any quarantine flag so the
            // relaunch doesn't stall on a Gatekeeper first-open dialog.
            _ = Self.runProcess("/usr/bin/xattr", ["-dr", "com.apple.quarantine", appBundleURL.path])

            // 6. Hand off to a detached shell that waits for this process to
            //    exit, then opens the new copy.
            try Self.spawnRelauncher(appPath: appBundleURL.path)
            AmpereLog.app("Ampere: Update %@ installed — relaunching", update.version)
            DispatchQueue.main.async { NSApp.terminate(nil) }
        } catch {
            failUpdate(error, attempt: attempt)
        }
    }

    /// Exchange `staged` and `live` atomically when the volume supports it
    /// (APFS does), falling back to two renames via `old`. On success the
    /// outgoing bundle is removed and `live` holds the new one.
    /// Internal (not private) so the swap postconditions — and the fallback
    /// rollback leaving `live` untouched — can be pinned by tests.
    static func swapIntoPlace(staged: URL, live: URL, old: URL) throws {
        let fm = FileManager.default
        if renamex_np(staged.path, live.path, UInt32(RENAME_SWAP)) == 0 {
            // `staged` now holds the outgoing bundle; best-effort cleanup.
            try? fm.removeItem(at: staged)
            return
        }
        // Fallback for volumes without RENAME_SWAP: two renames with an
        // unavoidable sub-millisecond gap where `live` is missing.
        try fm.moveItem(at: live, to: old)
        do {
            try fm.moveItem(at: staged, to: live)
        } catch {
            do {
                try fm.moveItem(at: old, to: live)  // roll back
            } catch let rollbackError {
                // Neither bundle is at the live path now. Leave both hidden
                // copies in place for manual recovery and say exactly that —
                // deleting them here would turn a bad state into an
                // unrecoverable one.
                throw UnrecoverableSwapError(message:
                    "Install failed mid-swap and rolling back also failed ("
                    + rollbackError.localizedDescription + "). Restore "
                    + old.lastPathComponent + " in " + live.deletingLastPathComponent().path
                    + " to \(live.lastPathComponent), or reinstall: brew reinstall --cask ampere")
            }
            throw error
        }
        try? fm.removeItem(at: old)
    }

    /// Cancel an in-flight download, or the question to the feed before it.
    /// No-op outside `.downloading` — the install stage is short and swaps
    /// atomically, so it isn't cancellable.
    func cancelUpdate() {
        guard case .downloading = updateState else { return }
        // Whatever the attempt still has to say is no longer wanted: its
        // answer from the feed, its download, its failure.
        updateAttempt &+= 1
        updateDownloadTask?.cancel()
        // The download completion handler maps the resulting
        // URLError.cancelled to a silent return; reset here too so the
        // footer reverts to the Update button instantly.
        updateState = .idle
    }

    // MARK: Helpers

    /// Stream-hash a file (the DMG is small today, but don't assume).
    private static func sha256OfFile(at url: URL) throws -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw UpdateError("Couldn't read the downloaded file")
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = autoreleasepool { handle.readData(ofLength: 1 << 20) }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func attachDMG(at dmgURL: URL) throws -> URL {
        let result = runProcess("/usr/bin/hdiutil", ["attach", dmgURL.path, "-nobrowse", "-readonly", "-plist"])
        guard result.status == 0 else {
            throw UpdateError("Couldn't mount the update image")
        }
        guard let plist = try? PropertyListSerialization.propertyList(from: result.stdout, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPoint = entities.compactMap({ $0["mount-point"] as? String }).first
        else {
            throw UpdateError("Couldn't locate the mounted update volume")
        }
        return URL(fileURLWithPath: mountPoint)
    }

    private static func detachDMG(_ mountPoint: URL) {
        // A just-finished copy can leave the volume transiently busy.
        let result = runProcess("/usr/bin/hdiutil", ["detach", mountPoint.path, "-quiet"])
        if result.status != 0 {
            _ = runProcess("/usr/bin/hdiutil", ["detach", mountPoint.path, "-force", "-quiet"])
        }
    }

    private static func locateApp(named name: String, in mountPoint: URL) throws -> URL {
        let exact = mountPoint.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: exact.path) { return exact }
        // Fall back to any .app in the image, in case the bundle is renamed.
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: mountPoint.path)) ?? []
        if let anyApp = contents.first(where: { $0.hasSuffix(".app") }) {
            return mountPoint.appendingPathComponent(anyApp)
        }
        throw UpdateError("No app found in the update image")
    }

    private static func verifyCodeSignature(newApp: URL, currentApp: URL) throws {
        try runChecked("/usr/bin/codesign", ["--verify", "--deep", "--strict", newApp.path],
                       failure: "New version failed code-signature verification")
        let newTeam = try teamIdentifier(of: newApp)
        let currentTeam = try teamIdentifier(of: currentApp)
        guard newTeam == currentTeam else {
            throw UpdateError("New version is signed by a different team (\(newTeam), expected \(currentTeam))")
        }
    }

    /// Team ID from `codesign -dvv` (written to stderr). Ad-hoc and unsigned
    /// binaries report `TeamIdentifier=not set`, which the uppercase-only
    /// capture below deliberately fails to match.
    private static func teamIdentifier(of bundle: URL) throws -> String {
        let result = runProcess("/usr/bin/codesign", ["-dvv", bundle.path])
        guard result.status == 0 else {
            throw UpdateError("\(bundle.lastPathComponent) has no readable code signature")
        }
        let text = String(decoding: result.stderr, as: UTF8.self)
        guard let team = firstCapture(#"TeamIdentifier=([A-Z0-9]{10})"#, in: text) else {
            throw UpdateError("\(bundle.lastPathComponent) has no Team ID (unsigned or ad-hoc)")
        }
        return team
    }

    /// Wait for our PID to exit (including the ≤6s SMC restore in the
    /// willTerminate observer), give the process table a beat to settle so
    /// the single-instance check in main.swift can't see a ghost of the old
    /// copy, then open the new one. The shell survives our exit — children
    /// are reparented to launchd, not killed.
    private static func spawnRelauncher(appPath: String) throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let quoted = appPath.replacingOccurrences(of: "'", with: "'\\''")
        let script = "while kill -0 \(pid) 2>/dev/null; do /bin/sleep 0.2; done; /bin/sleep 0.3; /usr/bin/open '\(quoted)'"
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", script]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
    }

    /// Run a tool to completion, capturing output. Both pipes are drained
    /// to EOF at the same time, before waiting: a child that fills one pipe
    /// (64 KB) while the parent still waits on the other blocks forever,
    /// and so would the parent. Internal so a test can drive it.
    @discardableResult
    static func runProcess(_ launchPath: String, _ arguments: [String]) -> (status: Int32, stdout: Data, stderr: Data) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: launchPath)
        task.arguments = arguments
        task.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        task.standardOutput = outPipe
        task.standardError = errPipe
        do {
            try task.run()
        } catch {
            return (-1, Data(), Data())
        }
        var stderr = Data()
        let stderrDrained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            stderr = errPipe.fileHandleForReading.readDataToEndOfFile()
            stderrDrained.signal()
        }
        let stdout = outPipe.fileHandleForReading.readDataToEndOfFile()
        stderrDrained.wait()
        task.waitUntilExit()
        return (task.terminationStatus, stdout, stderr)
    }

    private static func runChecked(_ launchPath: String, _ arguments: [String], failure: String) throws {
        let result = runProcess(launchPath, arguments)
        guard result.status == 0 else {
            let detail = String(decoding: result.stderr, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw UpdateError(detail.isEmpty ? failure : "\(failure): \(detail)")
        }
    }

    private static func firstCapture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }
}
