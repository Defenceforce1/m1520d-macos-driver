import Foundation
import CoreGraphics
import ImageIO

@main
struct TestScanCapture {
    static func main() throws {
        for dpi in [200, 300, 600, 1200] {
            let w = dpi == 200 ? 1653 : 501, h = dpi == 200 ? 2337 : 703
            let offset = dpi / 600
            let exact = ScanRegion(dpi: dpi, mode: .color, format: .png, x: offset, y: offset,
                                   width: w, height: h, outputDPIY: dpi, outputPixels: true)!
            precondition(exact.outputRows == h && Int(exact.imageRect.width) == w)
            precondition(Int(exact.imageRect.height) == (dpi == 1200 ? 352 : h))
            precondition(Int(exact.imageRect.minX) == offset)
        }
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("capture-fixture-" + UUID().uuidString)
        let region = ScanRegion(dpi: 75, mode: .grayscale, format: .png)!

        func installFixture(_ command: String) throws {
            let script = "#!/bin/sh\n[ \"$M1520D_SCAN_OWNER_PID\" = \"$PPID\" ] || exit 99\n"
            try (script + command + "\n").write(to: executable, atomically: true, encoding: .utf8)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        try installFixture("exit 27")
        do {
            _ = try capture(region: region, binary: executable)
            preconditionFailure("Expected ordinary sleep")
        } catch { precondition(error as? ScanCaptureFailure == .sleeping) }

        try installFixture("[ \"$M1520D_SCAN_AFTER_CANCEL\" = 1 ] || exit 90\nexit 25")
        do {
            _ = try capture(region: region, binary: executable)
            preconditionFailure("Expected failed readiness check")
        } catch { precondition(error as? ScanCaptureFailure == .unsettled) }

        let failures = [
            (20, "扫描器仍忙"), (21, "扫描器仍在预热"),
            (22, "设备已停止扫描"), (23, "USB 接口不可用"), (25, "未确认设备就绪"),
            (26, "无法归位"), (27, "仍在休眠")
        ]
        for (code, message) in failures {
            let afterFault = code == 27 ? "[ \"$M1520D_SCAN_AFTER_HOME_FAULT\" = 1 ] || exit 90\n" : ""
            try installFixture(afterFault + "exit \(code)")
            do {
                _ = try capture(region: region, binary: executable)
                preconditionFailure("An unsuccessful capture unexpectedly returned an image")
            } catch {
                precondition(error.localizedDescription.contains(message), error.localizedDescription)
            }
        }

        try installFixture("kill -TERM $$")
        do {
            _ = try capture(region: region, binary: executable)
            preconditionFailure("A terminated capture unexpectedly returned an image")
        } catch {
            precondition(error.localizedDescription.contains("信号"), error.localizedDescription)
        }

        try installFixture("[ \"$M1520D_SCAN_AFTER_CANCEL:$M1520D_SCAN_AFTER_HOME_FAULT\" = 1:1 ] || exit 90\n" +
                           "printf 'P5\\n620 876\\n255\\n'; /bin/dd if=/dev/zero bs=620 count=876 2>/dev/null")
        let data = try capture(region: region, binary: executable)
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        precondition(image.width == 620 && image.height == 876)

        let cropped = ScanRegion(dpi: 75, mode: .grayscale, format: .png, y: 8, width: 24, height: 24)!
        try installFixture("""
            [ -z "$M1520D_SCAN_AFTER_CANCEL" ] || exit 90
            [ -z "$M1520D_SCAN_AFTER_HOME_FAULT" ] || exit 90
            [ "$M1520D_SCAN_ROW_PROGRESS" = "1" ] || exit 98
            printf 'unrelated log\nM1520D_SCAN_ROWS 1\nM1520D_SCAN_ROWS 4\n' >&2
            printf 'M1520D_SCAN_ROWS 3\nM1520D_SCAN_ROWS 99999\nM1520D_SCAN_ROWS 6\n' >&2
            printf 'P5\n620 876\n255\n'; /bin/dd if=/dev/zero bs=620 count=876 2>/dev/null
            """)
        var updates: [Int] = []
        _ = try capture(region: cropped, binary: executable, onRows: { rows in
            updates.append(rows)
            return false
        })
        precondition(updates == [2, 4], "Incorrect crop progress \(updates)")

        try installFixture("""
            [ "$M1520D_SCAN_CANCEL_PIPE" = 1 ] || exit 97
            trap 'exit 96' TERM
            printf 'M1520D_SCAN_ROWS 4\n' >&2
            if read -r input; then exit 95; fi
            /bin/sleep 1.4
            /usr/bin/touch "${0%/*}/released"
            """)
        var start: UInt64 = 0
        do {
            _ = try capture(region: cropped, binary: executable, onRows: { rows in
                guard rows == 2 else { return false }
                start = DispatchTime.now().uptimeNanoseconds
                return true
            })
            preconditionFailure("An acquisition canceled from live row progress returned an image")
        } catch is CancellationError {}
        let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        precondition(CaptureShutdown.draining)
        precondition(elapsed < 1000 && !files.fileExists(atPath: directory.appendingPathComponent("released").path))
        try installFixture("""
            [ -f "${0%/*}/released" ] || exit 20
            [ "$M1520D_SCAN_AFTER_CANCEL" = 1 ] || exit 90
            printf 'P5\n620 876\n255\n'; /bin/dd if=/dev/zero bs=620 count=876 2>/dev/null
            """)
        var polls = 0
        do {
            _ = try capture(region: region, binary: executable, shouldCancel: { polls += 1; return polls >= 2 })
            preconditionFailure("A retry waiting for the platen ignored cancellation")
        } catch is CancellationError {}
        let retry = try capture(region: region, binary: executable)
        let retryImage = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(retry as CFData, nil)!, 0, nil)!
        precondition(retryImage.width == 620 && retryImage.height == 876)
        precondition(!CaptureShutdown.draining)
        print("Cancellation acknowledged after \(elapsed) ms, cancelled waiting retry and complete retry: OK")

        // An incomplete drain must refuse the queued retry without starting a
        // new helper. The following explicit attempt must still check readiness.
        let marker = files.temporaryDirectory
            .appendingPathComponent("io.github.m1520d.\(executable.lastPathComponent).draining")
        precondition(!files.fileExists(atPath: marker.path))
        try installFixture("""
            printf 'M1520D_SCAN_ROWS 4\n' >&2
            if read -r input; then exit 95; fi
            /bin/sleep 0.2
            exit 1
            """)
        do {
            _ = try capture(region: cropped, binary: executable, onRows: { _ in true })
            preconditionFailure("Expected cancellation")
        } catch is CancellationError {}
        try installFixture("""
            /usr/bin/touch "${0%/*}/ran"
            [ "$M1520D_SCAN_AFTER_CANCEL" = 1 ] || exit 90
            exit 25
            """)
        for shouldLaunch in [false, true] {
            do {
                _ = try capture(region: region, binary: executable)
                preconditionFailure("Unverified cleanup allowed a scan")
            } catch {
                precondition(error.localizedDescription.contains("未确认设备就绪"), error.localizedDescription)
            }
            precondition(files.fileExists(atPath: directory.appendingPathComponent("ran").path) == shouldLaunch)
        }
        try installFixture("""
            [ "$M1520D_SCAN_AFTER_CANCEL" = 1 ] || exit 90
            printf 'P5\n620 876\n255\n'; /bin/dd if=/dev/zero bs=620 count=876 2>/dev/null
            """)
        _ = try capture(region: region, binary: executable)
        precondition(!files.fileExists(atPath: marker.path))
        print("Unconfirmed cleanup blocked queued retry, readiness rechecked and marker cleared: OK")

        try installFixture("""
            printf 'M1520D_SCAN_ROWS 4\n' >&2
            if read -r input; then exit 95; fi
            exit 26
            """)
        do {
            _ = try capture(region: cropped, binary: executable, onRows: { _ in true })
            preconditionFailure("Expected user cancellation")
        } catch is CancellationError {}
        try installFixture("""
            [ "$M1520D_SCAN_AFTER_HOME_FAULT" = 1 ] || exit 90
            exit 27
            """)
        do {
            _ = try capture(region: region, binary: executable)
            preconditionFailure("Expected sleeping device")
        } catch { precondition(error as? ScanCaptureFailure == .sleepingAfterHomeFault) }
        // Simulate another client stopping while recovering from the fault.
        try Data([0x68]).write(to: marker)
        do {
            _ = try capture(region: region, binary: executable)
            preconditionFailure("Unfinished fault recovery allowed a queued scan")
        } catch { precondition(error.localizedDescription.contains("未确认设备就绪")) }
        try installFixture("""
            [ "$M1520D_SCAN_AFTER_HOME_FAULT" = 1 ] || exit 90
            printf 'P5\n620 876\n255\n'; /bin/dd if=/dev/zero bs=620 count=876 2>/dev/null
            """)
        _ = try capture(region: region, binary: executable)
        precondition(!files.fileExists(atPath: marker.path))
        print("Home fault discovered during cancelled drain survives sleep and interrupted owner: OK")

        if CommandLine.arguments.dropFirst().first == "--transport-fixture" {
            let helper = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
                .appendingPathComponent("test-capture-transport")
            let isolated = directory.appendingPathComponent(UUID().uuidString)
            try files.copyItem(at: helper, to: isolated)
            setenv("M1520D_MOCK_SCAN_DIR", directory.path, 1)
            defer { unsetenv("M1520D_MOCK_SCAN_DIR") }
            let high = ScanRegion(dpi: 600, mode: .color, format: .jpeg)!
            do {
                _ = try capture(region: high, binary: isolated, onRows: { $0 > 0 })
                preconditionFailure("Canceled 600 dpi page was returned")
            } catch is CancellationError {}
            let normal = ScanRegion(dpi: 300, mode: .color, format: .jpeg)!
            let page = try capture(region: normal, binary: isolated)
            let decoded = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(page as CFData, nil)!, 0, nil)!
            precondition(decoded.width == 2480 && decoded.height == 3506)
            for (y, expected) in [(0, 32), (7, 32), (8, 222), (3497, 222), (3498, 112), (3505, 112)] {
                let value = Int(pixel(decoded, x: 1240, y: y)[1])
                precondition(abs(value - expected) < 16, "Displaced A4 row \(y): \(value)")
            }
            let log = try String(contentsOf: directory.appendingPathComponent("releases"), encoding: .utf8)
            precondition(log == "4960 7015 1\n2496 3507 0\n")
            try files.removeItem(at: directory.appendingPathComponent("releases"))
            let glass = ScanRegion(dpi: 75, mode: .color, format: .png, width: fullPlatenWidth, useFullWidth: true)!
            let preview = try capture(region: glass, binary: isolated)
            let full = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(preview as CFData, nil)!, 0, nil)!
            precondition(full.width == 637 && full.height == 876)
            precondition(pixel(full, x: 619, y: 120)[1] == 222 && pixel(full, x: 620, y: 120)[1] == 73)
            // Image Capture rounds 210 mm to 1654 pixels at 200 dpi, while
            // the app's 2480-column grid yields 1653. Preserve either request.
            for width in [1653, 1654] {
                try files.removeItem(at: directory.appendingPathComponent("releases"))
                let area = ScanRegion(dpi: 200, mode: .color, format: .png,
                                      width: width, height: 2337, outputDPIY: 200,
                                      useFullWidth: width == 1654, outputPixels: true)!
                let data = try capture(region: area, binary: isolated)
                let source = CGImageSourceCreateWithData(data as CFData, nil)!
                let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
                precondition(image.width == width && image.height == 2337)
                // Column 1654 straddles the boundary between the paper
                // (222) and the platen marker (73) in a 1:2 ratio.
                precondition(pixel(image, x: width - 1, y: 120)[1] == (width == 1654 ? 123 : 222))
            }
            print("Mock USB: 200 dpi A4 retained both requested widths (1653 and 1654): OK")
            print("Mock USB: 600 dpi cancelled, drain, idle check and both 300 dpi A4 edge markers: OK")
        }

        let scanWidth = region.imageWidth, scanHeight = region.imageHeight
        let paper: [UInt8] = [225, 215, 255]
        let blueInk: [UInt8] = [35, 108, 225]
        let purpleInk: [UInt8] = [212, 125, 246]
        var fixture = Data("P6\n\(scanWidth) \(scanHeight)\n255\n".utf8)
        let inkWidth = scanWidth / 10
        let line = Array(repeating: paper, count: scanWidth - 2 * inkWidth).flatMap { $0 } +
            Array(repeating: blueInk, count: inkWidth).flatMap { $0 } +
            Array(repeating: purpleInk, count: inkWidth).flatMap { $0 }
        for _ in 0..<scanHeight { fixture.append(contentsOf: line) }
        try fixture.write(to: directory.appendingPathComponent("color.pnm"))
        try installFixture(#"/bin/cat "${0%/*}/color.pnm""#)
        let original = ScanRegion(dpi: 75, mode: .color, format: .png)!
        let corrected = ScanRegion(dpi: 75, mode: .color, format: .png, whitePaperCorrection: true)!
        let before = try capture(region: original, binary: executable)
        let after = try capture(region: corrected, binary: executable)
        let beforePaper = pixel(before, x: 10, y: 10)
        let afterPaper = pixel(after, x: 10, y: 10)
        precondition(beforePaper.max()! - beforePaper.min()! >= 30)
        precondition(afterPaper.max()! - afterPaper.min()! <= 2)
        precondition(pixel(before, x: scanWidth - inkWidth - 10, y: 10) ==
            pixel(after, x: scanWidth - inkWidth - 10, y: 10))
        precondition(pixel(before, x: scanWidth - 10, y: 10) == pixel(after, x: scanWidth - 10, y: 10))
        let narrowCrop = ScanRegion(dpi: 75, mode: .color, format: .png, x: (scanWidth - inkWidth) * 4,
                                    width: inkWidth * 4, whitePaperCorrection: true)!
        let noPaper = try capture(region: narrowCrop, binary: executable)
        precondition(pixel(noPaper, x: 10, y: 10) == pixel(before, x: scanWidth - 10, y: 10))
        precondition(ScanRegion(dpi: 75, mode: .grayscale, format: .png, whitePaperCorrection: true)?
            .whitePaperCorrection == false)
        // Keep the entire preferences domain in the disposable fixture directory.
        // Removing the last key alone leaves an empty plist in ~/Library/Preferences.
        let domain = directory.appendingPathComponent("io.github.m1520d.capture-test").path
        precondition(ScanPreferences.whitePaperCorrection(in: domain + ".ica"))
        CFPreferencesSetAppValue(ScanPreferences.whitePaperKey as CFString, kCFBooleanFalse, domain as CFString)
        let synchronized = CFPreferencesAppSynchronize(domain as CFString)
        precondition(synchronized && files.fileExists(atPath: domain + ".plist"))
        precondition(!ScanPreferences.whitePaperCorrection(in: domain + ".ica"))
        precondition(ScanPreferences.whitePaperCorrection(in: domain + ".install-test.ica"))
        print("Capture statuses, cancellation, PNG, live crop progress and default and explicit paper correction: OK")
    }

    private static func pixel(_ png: Data, x: Int, y: Int) -> [UInt8] {
        let source = CGImageSourceCreateWithData(png as CFData, nil)!
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        return pixel(image, x: x, y: y)
    }

    private static func pixel(_ image: CGImage, x: Int, y: Int) -> [UInt8] {
        let sample = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1))!
        var rgba = [UInt8](repeating: 0, count: 4)
        rgba.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                    bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue |
                                        CGBitmapInfo.byteOrder32Big.rawValue)!
            context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return Array(rgba.prefix(3))
    }
}
