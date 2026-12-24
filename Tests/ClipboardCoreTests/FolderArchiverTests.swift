import Foundation
import Testing
@testable import ClipboardCore

@Suite("Folder archiver")
struct FolderArchiverTests {
    @Test("cancelling stops the zipping")
    func cancelling() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderArchiverTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("Big", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Random, so that zipping it takes a while.
        let random = try #require(FileHandle(forReadingAtPath: "/dev/urandom")).readData(ofLength: 64 * 1024 * 1024)
        for number in 1...4 { try random.write(to: folder.appendingPathComponent("\(number).mp4")) }

        let archiver = FolderArchiver()
        let zipping = Task.detached { try archiver.zip(folder, into: directory) }
        try await Task.sleep(for: .milliseconds(200))
        let clock = ContinuousClock()
        let cancelledAt = clock.now
        archiver.cancel()

        await #expect(throws: (any Error).self) { try await zipping.value }
        print("ZIP PROBE cancelled zip returned after", clock.now - cancelledAt)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("Big.zip").path))
        let startedAt = clock.now
        _ = try FolderArchiver().zip(folder, into: directory)
        print("ZIP PROBE whole zip takes", clock.now - startedAt)
    }

    @Test("a zipper that was cancelled before it started does nothing")
    func cancelledBefore() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderArchiverTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("Small", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let archiver = FolderArchiver()
        archiver.cancel()

        #expect(throws: (any Error).self) { try archiver.zip(folder, into: directory) }
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("Small.zip").path))
    }

    @Test("TEMPORARY: what each way puts into the archive")
    func probe() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory
            .appendingPathComponent("FolderArchiverTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? files.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("Pr\u{FC}fung", isDirectory: true)
        try files.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: folder.appendingPathComponent("\u{E4}.txt"))
        try Data("b".utf8).write(to: folder.appendingPathComponent("sub/run.sh"))
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appendingPathComponent("sub/run.sh").path)
        try Data("ds".utf8).write(to: folder.appendingPathComponent(".DS_Store"))
        try files.createSymbolicLink(at: folder.appendingPathComponent("link"), withDestinationURL: URL(fileURLWithPath: "sub"))
        for name in ["user.note", "com.apple.ResourceFork", "com.apple.quarantine"] {
            let value = Array("0081;0;x;".utf8)
            print("ZIP PROBE setxattr", name, setxattr(folder.appendingPathComponent("\u{E4}.txt").path, name, value, value.count, 0, 0))
        }

        func run(_ tool: String, _ arguments: [String]) throws -> String {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let text = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: text, as: UTF8.self) + "status \(process.terminationStatus)"
        }
        func show(_ way: String, _ archive: URL) throws {
            for line in try run("/usr/bin/zipinfo", ["-v", archive.path]).split(separator: "\n")
            where line.contains("  Central directory entry") || line.contains("general purpose") || line.contains("Unix file attributes")
                || line.contains("file system or operating system of origin") || line.contains("extended local header") {
                print("ZIP PROBE", way, "|", line)
            }
            for line in try run("/usr/bin/unzip", ["-l", archive.path]).split(separator: "\n") { print("ZIP PROBE", way, "|", line) }
        }

        var coordinationError: NSError?
        var copyError: Error?
        let uploading = directory.appendingPathComponent("uploading.zip")
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordinationError) { archive in
            do { try files.copyItem(at: archive, to: uploading) } catch { copyError = error }
        }
        if let copyError { throw copyError }
        try show("uploading", uploading)
        for (way, options) in [("norsrc", ["--norsrc"]), ("sequester", ["--sequesterRsrc"]), ("plain", [])] as [(String, [String])] {
            let archive = directory.appendingPathComponent("\(way).zip")
            print("ZIP PROBE", way, "|", try run("/usr/bin/ditto", ["-c", "-k"] + options + ["--keepParent", folder.path, archive.path]))
            try show(way, archive)
        }
    }
}
