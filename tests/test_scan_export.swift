import AppKit
import Darwin

@main
struct ScanExportTest {
    static func main() throws {
        if CommandLine.arguments.dropFirst() == ["75", "gray"] {
            FileHandle.standardOutput.write(Data("P5\n620 876\n255\n".utf8))
            FileHandle.standardOutput.write(Data(repeating: 230, count: 620 * 876))
            return
        }

        let workspace = try TemporaryWorkspace(prefix: "M1520D-export-test")
        let fixture = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let region = ScanRegion(dpi: 75, mode: .grayscale, format: .png)!
        let page = try ScanPage(region: region, binary: fixture, directory: workspace.directory)
        let shared = workspace.directory.appendingPathComponent("shared", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: false)
        _ = try command("/bin/chmod", ["+a", "_www allow read,search,file_inherit,directory_inherit", shared.path])

        let fresh = shared.appendingPathComponent("private.pdf")
        try ScanPDF.write([page], to: fresh)
        precondition(CGPDFDocument(fresh as CFURL)?.numberOfPages == 1)
        let privateFile = try metadata(fresh)
        precondition(privateFile.permissions == 0o600 && privateFile.acl.isEmpty)

        let oldBytes = Data("existing shared document".utf8)
        let existing = shared.appendingPathComponent("existing.pdf")
        try oldBytes.write(to: existing)
        _ = try command("/bin/chmod", ["664", existing.path])
        _ = try command("/bin/chmod", ["+a", "staff allow read,readattr", existing.path])
        let before = try metadata(existing)
        precondition(!before.acl.isEmpty)
        try ScanPDF.write([page, page], to: existing)
        let after = try metadata(existing)
        precondition(after == before)
        precondition(CGPDFDocument(existing as CFURL)?.numberOfPages == 2)

        let readOnly = shared.appendingPathComponent("read-only.pdf")
        try oldBytes.write(to: readOnly)
        _ = try command("/bin/chmod", ["444", readOnly.path])
        if geteuid() != 0 {
            expectFailure { try ScanPDF.write([page], to: readOnly) }
            try expect(Data(contentsOf: readOnly) == oldBytes)
        }

        let externalFile = workspace.directory.appendingPathComponent("untouched.pdf")
        try oldBytes.write(to: externalFile)
        let link = shared.appendingPathComponent("link.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: externalFile)
        expectFailure { try ScanPDF.write([page], to: link) }
        try expect(Data(contentsOf: externalFile) == oldBytes)
        try expect(FileManager.default.destinationOfSymbolicLink(atPath: link.path) == externalFile.path)

        let previousPDF = try Data(contentsOf: existing)
        try FileManager.default.removeItem(at: page.imageURL)
        expectFailure { try ScanPDF.write([page], to: existing) }
        try expect(Data(contentsOf: existing) == previousPDF)
        try expect(metadata(existing) == before)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: shared.path)
        precondition(!leftovers.contains { $0.hasPrefix(".m1520d-") })
        print("Scan export: private new PDF in inherited ACL folder, preserved owner/group/mode/ACL on overwrite, original intact on failure: OK")
    }

    private struct Metadata: Equatable {
        var owner: uid_t
        var group: gid_t
        var permissions: mode_t
        var acl: [String]
    }

    private static func metadata(_ url: URL) throws -> Metadata {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(.EIO) }
        let listing = try command("/bin/ls", ["-led", url.path])
        return Metadata(owner: info.st_uid, group: info.st_gid, permissions: info.st_mode & 0o777,
                        acl: Array(listing.split(separator: "\n").dropFirst().map(String.init)))
    }

    private static func command(_ executable: String, _ arguments: [String]) throws -> String {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.standardOutput = pipe
        try task.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw POSIXError(.EIO) }
        return String(decoding: data, as: UTF8.self)
    }

    private static func expect(_ result: Bool) { precondition(result) }

    private static func expectFailure(_ action: () throws -> Void) {
        do {
            try action()
            preconditionFailure("An overwrite that should have failed succeeded.")
        } catch { }
    }
}
