import XCTest
import AppKit

/// `program-icon.sh` gives the program `run.sh` builds the app's icon. That
/// program is a bare one, not an app bundle, so it has no icon of its own,
/// and once the panel was dragged off the menu bar the Dock showed its
/// stand-in for a program: a dark tile that says "exec" (the owner's
/// screenshot, 2026-12-25). The icon goes on the file itself, as an 'icns'
/// resource in its resource fork with the "has a custom icon" flag, which
/// is where the Dock reads it (measured that day with a stand-in program
/// that turns from a menu bar app into a Dock app, with and without it).
///
/// What is held here is what `run.sh` relies on: the program's contents
/// stay as they are, so it is the same program with the same signature; the
/// icon comes off whole before a build, which must not meet it; and when
/// the tools that put it on fail, the run goes on with nothing left on the
/// file.
final class ProgramIconTests: XCTestCase {

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // AmpereTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // repo

    private static let script = repoRoot.appending(path: "program-icon.sh").path
    private static let icon = repoRoot.appending(path: "Ampere.icns")

    /// Where the test keeps its programs. It is the script's temporary
    /// folder too, so what the script leaves behind would show here.
    private var folder: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = FileManager.default.temporaryDirectory
            .appending(path: "ampere-program-icon-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    /// Runs `executable`, returning everything it wrote and how it exited.
    private func run(_ executable: String, _ arguments: [String],
                     environment: [String: String]? = nil) -> (output: String, status: Int32) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        if let environment { task.environment = environment }
        let output = Pipe()
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output
        task.standardError = output
        do { try task.run() } catch { return ("\(error)", -1) }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return (String(decoding: data, as: UTF8.self), task.terminationStatus)
    }

    /// Runs bash lines the way `run.sh` runs the script's: sourced, under
    /// `set -euo pipefail`, so a step that fails would end the run. `tools`
    /// goes in front of the path, for a stand-in `xcrun`.
    private func bash(_ lines: String, _ arguments: [String], tools: URL? = nil) -> (output: String, status: Int32) {
        run("/bin/bash", ["-c", "set -euo pipefail; source \"$0\"; " + lines, Self.script] + arguments,
            environment: ["PATH": (tools.map { $0.path + ":" } ?? "") + "/usr/bin:/bin",
                          "TMPDIR": folder.path + "/"])
    }

    /// A small file to stand for a program.
    private func smallProgram(_ name: String = "Program") throws -> URL {
        let file = folder.appending(path: name)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
        return file
    }

    /// A stand-in `xcrun`, in a folder of its own to put in front of the path.
    private func tools(xcrun body: String) throws -> URL {
        let tools = folder.appending(path: "tools-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let xcrun = tools.appending(path: "xcrun")
        try Data(("#!/bin/bash\n" + body + "\n").utf8).write(to: xcrun)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: xcrun.path)
        return tools
    }

    /// The file's resource fork; empty when it has none.
    private func resourceFork(of file: URL) -> Data {
        (try? Data(contentsOf: URL(fileURLWithPath: file.path + "/..namedfork/rsrc"))) ?? Data()
    }

    /// The file's Finder information, nil when it has none: 32 bytes, with
    /// the Finder's flags in the ninth and tenth.
    private func finderInformation(of file: URL) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: 32)
        return getxattr(file.path, "com.apple.FinderInfo", &bytes, bytes.count, 0, 0) == bytes.count ? bytes : nil
    }

    /// Whether the file says it has an icon of its own (kHasCustomIcon, 0x0400).
    private func saysItHasAnIcon(_ file: URL) -> Bool {
        ((finderInformation(of: file)?[8] ?? 0) & 0x04) != 0
    }

    /// What the folder holds, by name.
    private func names() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
    }

    /// How often the file's resource fork holds `data`.
    private func count(of data: Data, inResourceForkOf file: URL) -> Int {
        let fork = resourceFork(of: file)
        var found = 0
        var from = fork.startIndex
        while let range = fork.range(of: data, in: from..<fork.endIndex) {
            found += 1
            from = range.upperBound
        }
        return found
    }

    /// A copy of a program: its contents, and that it can be run. Nothing
    /// that is kept beside the contents comes along, which is where an icon
    /// is kept. A copy of the whole file (FileManager's) brings an icon with
    /// it, and the build's own program may carry one, since `run.sh` puts
    /// it on that very file: after a `./run.sh` that left the next build
    /// nothing to link, the test below started from two programs that
    /// already had the icon and failed (the review of 2026-12-25).
    private func plainCopy(of program: URL, to copy: URL) throws {
        try Data(contentsOf: program).write(to: copy)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: copy.path)
    }

    /// The icon is on the file, the system shows the file with it, and the
    /// program is the program it was: the same bytes, under a signature that
    /// still verifies. The program here is the app's own, as this build made
    /// and signed it: the build puts it beside the tests, which are built
    /// against it. Its contents are copied, the copy is never run, and the
    /// build's file is only read, so the test comes out the same whether or
    /// not that file carries the icon.
    func testTheProgramGetsTheAppsIcon_AndStaysTheProgramItWas() throws {
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "Ampere")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            return XCTFail("the app's program is not beside the tests at \(binary.path)")
        }
        let found = (fork: resourceFork(of: binary), information: finderInformation(of: binary))
        let program = folder.appending(path: "Program")
        let plain = folder.appending(path: "Plain")
        try plainCopy(of: binary, to: program)
        try plainCopy(of: binary, to: plain)
        let contents = try Data(contentsOf: program)
        XCTAssertEqual(run("/usr/bin/codesign", ["--verify", program.path]).status, 0, "the copy verifies to begin with")
        XCTAssertTrue(resourceFork(of: program).isEmpty)
        XCTAssertFalse(saysItHasAnIcon(program))

        let result = bash("program_icon \"$1\" \"$2\"; echo 'the run goes on'", [program.path, Self.icon.path])
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output, "the run goes on\n", "nothing to say when it worked")

        let icon = try Data(contentsOf: Self.icon)
        XCTAssertEqual(count(of: icon, inResourceForkOf: program), 1, "the file carries the icon, byte for byte")
        XCTAssertTrue(saysItHasAnIcon(program))
        XCTAssertNotEqual(NSWorkspace.shared.icon(forFile: program.path).tiffRepresentation,
                          NSWorkspace.shared.icon(forFile: plain.path).tiffRepresentation,
                          "the system shows the file with its own icon, not a program's stand-in")

        XCTAssertEqual(try Data(contentsOf: program), contents, "the program's contents are untouched")
        let verified = run("/usr/bin/codesign", ["--verify", program.path])
        XCTAssertEqual(verified.status, 0, "its signature still verifies: \(verified.output)")
        XCTAssertEqual(try names(), ["Program", "Plain"], "the script leaves nothing of its own behind")

        // A program that carries the icon is what the build's own may be.
        // A copy of its contents starts without one, as the two above did.
        let again = folder.appending(path: "Again")
        try plainCopy(of: program, to: again)
        XCTAssertTrue(resourceFork(of: again).isEmpty)
        XCTAssertFalse(saysItHasAnIcon(again))
        XCTAssertEqual(try Data(contentsOf: again), contents)
        XCTAssertEqual(resourceFork(of: binary), found.fork, "the build's own program is left as it was found")
        XCTAssertEqual(finderInformation(of: binary), found.information)
    }

    /// `run.sh` takes the icon off before every build and puts it on after,
    /// and the script may be sourced by hand and the icon put on a file that
    /// has it: twice on is the same as once (one icon, a fork of the same
    /// size; Rez leaves the number of the file it had open in the fork, so
    /// its bytes are not compared), off takes all of it, and off with
    /// nothing on is fine.
    func testPuttingItOnTwiceIsTheSameAsOnce_AndItComesOffWhole() throws {
        let program = try smallProgram()
        let contents = try Data(contentsOf: program)
        let icon = try Data(contentsOf: Self.icon)
        let on = "program_icon \"$1\" \"$2\""

        XCTAssertEqual(bash(on, [program.path, Self.icon.path]).status, 0)
        let size = resourceFork(of: program).count
        let information = finderInformation(of: program)
        XCTAssertEqual(count(of: icon, inResourceForkOf: program), 1)
        XCTAssertTrue(saysItHasAnIcon(program))

        XCTAssertEqual(bash(on, [program.path, Self.icon.path]).status, 0)
        XCTAssertEqual(resourceFork(of: program).count, size)
        XCTAssertEqual(count(of: icon, inResourceForkOf: program), 1)
        XCTAssertEqual(finderInformation(of: program), information)

        let off = bash("program_icon_off \"$1\"; program_icon_off \"$1\"; echo 'the run goes on'", [program.path])
        XCTAssertEqual(off.status, 0)
        XCTAssertEqual(off.output, "the run goes on\n")
        XCTAssertTrue(resourceFork(of: program).isEmpty)
        XCTAssertNil(finderInformation(of: program), "nothing a signing step would refuse is left")
        XCTAssertEqual(try Data(contentsOf: program), contents)
    }

    /// Rez and SetFile come with Xcode and may not be there, or may fail.
    /// The icon is a nicety: the run goes on, a line says what is missing,
    /// and the file carries nothing, half an icon least of all (a resource
    /// fork with no flag would still be refused by a signing step).
    func testWhenTheToolsFail_TheRunGoesOn_WithNothingLeftOnTheFile() throws {
        let program = try smallProgram()
        let contents = try Data(contentsOf: program)
        let on = "program_icon \"$1\" \"$2\"; echo 'the run goes on'"
        let cases: [(String, URL?, String)] = [
            ("neither tool works", try tools(xcrun: "exit 1"), Self.icon.path),
            // The resource goes on, the flag does not: the resource comes off again.
            ("SetFile fails after Rez worked", try tools(xcrun: "[ \"$1\" != SetFile ] || exit 1\nexec /usr/bin/xcrun \"$@\""), Self.icon.path),
            ("the icon file is not there", nil, folder.appending(path: "No.icns").path),
        ]
        for (name, tools, icon) in cases {
            let result = bash(on, [program.path, icon], tools: tools)
            XCTAssertEqual(result.status, 0, name)
            XCTAssertTrue(result.output.hasSuffix("the run goes on\n"), "\(name): \(result.output)")
            XCTAssertTrue(result.output.contains("the app's icon could not be put on \(program.path)"), "\(name): \(result.output)")
            XCTAssertEqual(result.output.split(separator: "\n").count, 2, "\(name): one line says so, \(result.output)")
            XCTAssertTrue(resourceFork(of: program).isEmpty, name)
            XCTAssertNil(finderInformation(of: program), name)
            XCTAssertEqual(try Data(contentsOf: program), contents, name)
        }
        XCTAssertEqual(try names().filter { !$0.hasPrefix("tools-") }, ["Program"], "no work folder is left behind")
    }

    /// Rez makes the file it is told to write to. A program that is not
    /// there (a first build that failed) must not appear as an empty file
    /// with an icon, for `run.sh` to try to start.
    func testAProgramThatIsNotThere_IsNotMade() throws {
        let missing = folder.appending(path: "Missing")
        let result = bash("program_icon_off \"$1\"; program_icon \"$1\" \"$2\"; echo 'the run goes on'",
                          [missing.path, Self.icon.path])
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output, "the run goes on\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        XCTAssertEqual(try names(), [])
    }

    /// `run.sh` in its order: the icon comes off before the build, goes on
    /// after it, and the program starts last, with the icon on. The icon is
    /// the one in the repository, which the release's own icon is made from.
    func testRunScript_TakesTheIconOffBeforeTheBuild_AndPutsItOnBeforeTheStart() throws {
        let text = try String(contentsOf: Self.repoRoot.appending(path: "run.sh"), encoding: .utf8)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        func line(_ matches: (String) -> Bool) -> Int? { lines.firstIndex { !$0.hasPrefix("#") && matches($0) } }

        let sourced = try XCTUnwrap(line { $0 == "source ./program-icon.sh" }, "run.sh no longer reads program-icon.sh")
        let off = try XCTUnwrap(line { $0 == "program_icon_off .build/debug/Ampere" }, "run.sh no longer takes the icon off")
        let build = try XCTUnwrap(line { $0.hasPrefix("swift build ") }, "run.sh no longer builds")
        let on = try XCTUnwrap(line { $0 == "program_icon .build/debug/Ampere Ampere.icns" }, "run.sh no longer puts the icon on")
        let start = try XCTUnwrap(line { $0 == ".build/debug/Ampere" }, "run.sh no longer starts the program on a line of its own")
        XCTAssertEqual([sourced, off, build, on, start], [sourced, off, build, on, start].sorted(),
                       "read, off, build, on, start: in that order")
        XCTAssertEqual(Set([sourced, off, build, on, start]).count, 5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: Self.icon.path), "the icon run.sh names is in the repository")
    }
}
