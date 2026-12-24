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
}
