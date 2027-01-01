import XCTest
import AppKit
import ImageIO
import zlib
@testable import Ampere

/// Draws the picture of the panel that the README and the website show
/// (screenshot.sh): the panel as the menu bar opens it, on a paid license,
/// charging toward its upper bound with a Keep Awake session running, in
/// the frame a screenshot of it has. Nothing here touches hardware:
/// PanelSnapshot builds the monitor and draws the panel, and says how. The
/// export is skipped unless AMPERE_SCREENSHOT_DIR names the output
/// directory, so a normal `swift test` run is unaffected.
@MainActor
final class ScreenshotTests: XCTestCase {
    func testExportPictures() throws {
        guard let dir = ProcessInfo.processInfo.environment["AMPERE_SCREENSHOT_DIR"] else {
            throw XCTSkip("AMPERE_SCREENSHOT_DIR not set; only screenshot.sh runs this exporter")
        }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try PanelSnapshot.stampReleaseVersion()

        // The two stores the panel reads, in a folder of this run's own.
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ampere-screenshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // A paid license. The server override guarantees the manager's
        // deferred verify (15 s after init) can never reach the real
        // license server with the placeholder registration, even if the
        // process outlives that timer.
        let stored = try XCTUnwrap(UserDefaults(suiteName: folder.appendingPathComponent("registration").path))
        stored.set("http://127.0.0.1:9", forKey: "registration.serverURL")
        stored.set(true, forKey: "registration.active")
        stored.set("alex@example.com", forKey: "registration.email")
        stored.set("Alex Appleseed", forKey: "registration.name")
        let registration = RegistrationManager(defaults: stored, deviceSerial: "TESTSERIAL")
        XCTAssertEqual(registration.tier, .paid)

        // Fahrenheit, as the picture has shown from its first version. Left
        // unset, the panel follows this Mac's region.
        let settings = try XCTUnwrap(UserDefaults(suiteName: folder.appendingPathComponent("panel").path))
        settings.set(true, forKey: "ui.useFahrenheit")

        let monitor = PanelSnapshot.monitor(prefs: [
            "chargeUpperBound": Self.upperBound,
            "keepAwakeEnabled": true,
            "keepAwakeMinutes": 120,
            // Mid-afternoon: "until 3:45 PM" reads naturally beside "2 hours".
            "keepAwakeDeadline": PanelSnapshot.nextClockTime(hour: 15, minute: 45).timeIntervalSince1970,
        ])
        monitor.state = Self.battery
        monitor.chargeToUpperBound = true

        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        // Each size is drawn at its own scale rather than one scaled down
        // from the other: small text comes out the way a screen of that
        // kind shows it.
        for (file, scale) in [("screenshot.png", 1.0), ("screenshot-2x.png", 2.0)] {
            let panel = try PanelSnapshot.capture(file, monitor: monitor, registration: registration,
                                                  scale: scale, settings: settings)
            guard let drawn = panel.cgImage else { throw PanelSnapshot.ExportError("no image for \(file)") }
            let picture = try Self.framed(drawn, size: panel.size, scale: scale)
            try Self.png(picture, title: "Ampere \(AppVersion.current)").write(to: out.appendingPathComponent(file))
        }
    }

    // MARK: - The scene

    /// A Mac on its charger at 59%, eight minutes from an upper bound of
    /// 70. The website's two labels over the picture quote this scene
    /// ("Charging to 70%" and "99% health · 17 cycles", in the azcode
    /// repo's sites/ampere/index.html): a change to the bound, the health
    /// or the cycle count goes there too.
    private static let upperBound = 70
    private static let battery = BatteryState(
        percentage: 59, cycleCount: 17, isCharging: true, adapterConnected: true, health: "99%",
        temperature: 30.06, timeRemaining: "", designCapacity: 6249, maxCapacity: 6187,
        currentCapacity: 3508, amperage: 5140, voltage: 12.36, adapterWatts: 69.2,
        adapterAmperage: 3540, adapterVoltage: 19.53, electronicsWatts: 5.7, batteryWatts: 63.5,
        batteryAgeYears: "1y 6m", batteryAgeDays: "548d", fullyCharged: false)

    // MARK: - The frame

    /// What a screenshot of the panel has around it: round corners, a
    /// hairline, a soft shadow that falls a little below, and see-through
    /// margins to hold the shadow. In points, measured off the screenshot
    /// the website showed before this exporter (the panel of 0.0.58), so a
    /// picture from here sits in the page exactly where that one did.
    private enum Frame {
        static let left = 36.0, right = 36.0, top = 32.0, bottom = 40.0
        static let cornerRadius = 20.0
        static let shadowBlur = 17.0, shadowDrop = 4.0, shadowOpacity = 0.24
        static let hairlineOpacity = 0.30
    }

    /// `panel`, which is `size` points drawn at `scale` pixels per point,
    /// in its frame.
    private static func framed(_ panel: CGImage, size: CGSize, scale: CGFloat) throws -> CGImage {
        let width = size.width + Frame.left + Frame.right
        let height = size.height + Frame.top + Frame.bottom
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int(width * scale), height: Int(height * scale),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw PanelSnapshot.ExportError("no canvas for the picture's frame") }
        context.scaleBy(x: scale, y: scale)
        // Core Graphics counts from the bottom left.
        let place = CGRect(x: Frame.left, y: Frame.bottom, width: size.width, height: size.height)
        let outline = CGPath(roundedRect: place, cornerWidth: Frame.cornerRadius,
                             cornerHeight: Frame.cornerRadius, transform: nil)

        // The shadow, cast by the panel's shape. A shadow's offset and blur
        // are in pixels whatever the context's scale, hence the factors.
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -Frame.shadowDrop * scale),
                          blur: Frame.shadowBlur * scale,
                          color: CGColor(gray: 0, alpha: Frame.shadowOpacity))
        context.addPath(outline)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fillPath()
        context.restoreGState()

        // The hairline: a line two pixels wide along the edge, whose inner
        // half the panel then covers.
        context.addPath(outline)
        context.setStrokeColor(CGColor(gray: 0, alpha: Frame.hairlineOpacity))
        context.setLineWidth(2 / scale)
        context.strokePath()

        context.addPath(outline)
        context.clip()
        context.interpolationQuality = .high
        context.draw(panel, in: place)
        guard let picture = context.makeImage() else {
            throw PanelSnapshot.ExportError("the picture's frame could not be drawn")
        }
        return picture
    }

    // MARK: - The file

    /// `image` as a PNG file that carries `title` the way a PNG keeps a
    /// title: a text chunk named "Title". The website's tests read it from
    /// the pictures on the page, to see that they were taken from the
    /// version the page names.
    private static func png(_ image: CGImage, title: String) throws -> Data {
        // A PNG is an 8-byte signature and then chunks: a length, a
        // four-letter type, the data, and a checksum of type and data, the
        // numbers written high byte first. The header chunk comes first
        // and is 13 bytes of data, so the signature and the header are the
        // file's first 33 bytes, and the title goes right after them.
        let header = 33
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
              png.count > header, png.subdata(in: 8..<16) == Data([0, 0, 0, 13]) + Data("IHDR".utf8)
        else { throw PanelSnapshot.ExportError("PNG encoding failed") }
        // A text chunk holds Latin-1: its name, a zero byte, the text.
        guard let text = title.data(using: .isoLatin1) else {
            throw PanelSnapshot.ExportError("a PNG title cannot hold \"\(title)\"")
        }
        var typed = Data("tEXt".utf8)
        typed.append(Data("Title".utf8))
        typed.append(0)
        typed.append(text)
        let checksum = typed.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
        func highByteFirst(_ number: UInt32) -> Data { withUnsafeBytes(of: number.bigEndian) { Data($0) } }
        var file = Data(png.prefix(header))
        file.append(highByteFirst(UInt32(typed.count - 4)))
        file.append(typed)
        file.append(highByteFirst(UInt32(truncatingIfNeeded: checksum)))
        file.append(png.dropFirst(header))
        return file
    }

    // MARK: - Tests of the frame and the file

    /// A plain red rectangle stands in for the panel.
    private static func red(width: Int, height: Int) throws -> CGImage {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    /// Red, green, blue and opacity of one pixel, counted from the top left.
    private static func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
        let at = y * image.bytesPerRow + x * 4
        return Array(bytes[at..<at + 4])
    }

    /// The page and the README lay the picture out by these numbers: the
    /// panel keeps its pixels and sits 36 points in and 32 down, its
    /// corners are cut round, and the shadow is the same on both sides and
    /// heavier below than above. At both scales the export uses.
    func testTheFrameHoldsThePanelWhereAScreenshotHasIt() throws {
        for scale in [1, 2] {
            let panel = try Self.red(width: 100 * scale, height: 80 * scale)
            let picture = try Self.framed(panel, size: CGSize(width: 100, height: 80), scale: CGFloat(scale))
            XCTAssertEqual(picture.width, (36 + 100 + 36) * scale, "at \(scale)x")
            XCTAssertEqual(picture.height, (32 + 80 + 40) * scale, "at \(scale)x")
            let left = 36 * scale, top = 32 * scale, right = (36 + 100) * scale - 1, bottom = (32 + 80) * scale - 1
            let red: [UInt8] = [255, 0, 0, 255]

            // The panel's own pixels, at its middle and at the middle of
            // each edge, are what went in.
            XCTAssertEqual(try Self.pixel(picture, x: (left + right) / 2, y: (top + bottom) / 2), red, "at \(scale)x")
            XCTAssertEqual(try Self.pixel(picture, x: left, y: (top + bottom) / 2), red, "left edge at \(scale)x")
            XCTAssertEqual(try Self.pixel(picture, x: right, y: (top + bottom) / 2), red, "right edge at \(scale)x")
            XCTAssertEqual(try Self.pixel(picture, x: (left + right) / 2, y: top), red, "top edge at \(scale)x")
            XCTAssertEqual(try Self.pixel(picture, x: (left + right) / 2, y: bottom), red, "bottom edge at \(scale)x")

            // Its four corners are cut away: no red there.
            for (x, y) in [(left, top), (right, top), (left, bottom), (right, bottom)] {
                XCTAssertEqual(try Self.pixel(picture, x: x, y: y)[0], 0, "corner \(x),\(y) at \(scale)x")
            }

            // Just outside the edge is the hairline over the shadow, the
            // same to the left and to the right.
            let besideLeft = try Self.pixel(picture, x: left - 1, y: (top + bottom) / 2)
            let besideRight = try Self.pixel(picture, x: right + 1, y: (top + bottom) / 2)
            XCTAssertEqual(besideLeft, besideRight, "at \(scale)x")
            XCTAssertEqual(besideLeft[0], 0, "dark, not the panel's red, at \(scale)x")
            XCTAssertGreaterThan(besideLeft[3], 60, "the hairline shows at \(scale)x")

            // Ten points out, the shadow is heavier below than above, and
            // the picture's own corners are clear.
            let above = try Self.pixel(picture, x: (left + right) / 2, y: top - 10 * scale)
            let below = try Self.pixel(picture, x: (left + right) / 2, y: bottom + 10 * scale)
            XCTAssertGreaterThan(below[3], above[3], "at \(scale)x")
            XCTAssertGreaterThan(above[3], 0, "some shadow above too, at \(scale)x")
            for (x, y) in [(0, 0), (picture.width - 1, 0), (0, picture.height - 1), (picture.width - 1, picture.height - 1)] {
                XCTAssertEqual(try Self.pixel(picture, x: x, y: y)[3], 0, "picture corner \(x),\(y) at \(scale)x")
            }
        }
    }

    /// The title written into the file is read back by the system's own
    /// PNG reader, and the picture is still the picture.
    func testThePictureFileCarriesItsTitle() throws {
        let file = try Self.png(try Self.red(width: 8, height: 6), title: "Ampere 9.9.9")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(file as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let png = try XCTUnwrap(properties[kCGImagePropertyPNGDictionary] as? [CFString: Any])
        XCTAssertEqual(png[kCGImagePropertyPNGTitle] as? String, "Ampere 9.9.9")
        let picture = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(picture.width, 8)
        XCTAssertEqual(picture.height, 6)

        XCTAssertThrowsError(try Self.png(try Self.red(width: 8, height: 6), title: "Ampère ⚡"),
                             "A title the chunk cannot hold is refused, not mangled")
    }
}
