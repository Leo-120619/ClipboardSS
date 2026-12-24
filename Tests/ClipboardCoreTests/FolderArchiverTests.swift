import Foundation
import Testing
@testable import ClipboardCore

@Suite("Folder archiver")
struct FolderArchiverTests {
    @Test("the archive holds the folder and nothing else")
    func contents() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory
            .appendingPathComponent("FolderArchiverTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? files.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("Trip", isDirectory: true)
        try files.createDirectory(at: folder.appendingPathComponent("photos"), withIntermediateDirectories: true)
        let photo = folder.appendingPathComponent("photos/1.jpg")
        try Data("a".utf8).write(to: photo)
        // Other systems would show this as a file of its own, "._1.jpg".
        let note = Array("0081;0;x;".utf8)
        #expect(setxattr(photo.path, "com.apple.quarantine", note, note.count, 0, 0) == 0)
        // Leads nowhere.
        try files.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "gone")

        let archive = try FolderArchiver().zip(folder, into: directory)

        let zipinfo = Process()
        let output = Pipe()
        zipinfo.executableURL = URL(fileURLWithPath: "/usr/bin/zipinfo")
        zipinfo.arguments = ["-1", archive.path]
        zipinfo.standardOutput = output
        try zipinfo.run()
        let listing = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        zipinfo.waitUntilExit()
        let names = Set(listing.split(separator: "\n").map(String.init))
        let expected: Set<String> = ["Trip/", "Trip/photos/", "Trip/photos/1.jpg", "Trip/link"]
        #expect(names == expected)
    }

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
        archiver.cancel()

        await #expect(throws: (any Error).self) { try await zipping.value }
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("Big.zip").path))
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
}
