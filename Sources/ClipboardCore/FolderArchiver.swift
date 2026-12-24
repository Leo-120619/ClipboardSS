import Foundation

/// Turns a folder into a single `.zip` so it can travel through the one-file transfer
/// protocol; every receiver (Mac, Windows, phone) gets an ordinary zip file.
public final class FolderArchiver: @unchecked Sendable {
    private let coordinator = NSFileCoordinator()
    private let lock = NSLock()
    private var isCancelled = false
    /// Writes the archive.
    private var process: Process?

    public init() {}

    /// Stops a running `zip`, which then throws. Can be called from any thread.
    public func cancel() {
        lock.lock()
        isCancelled = true
        process?.terminate()
        lock.unlock()
        coordinator.cancel()
    }

    /// True when `url` is a directory (including packages such as `.app` or `.rtfd`).
    public static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    /// Zips `directory` into `destinationDirectory` as `<folder name>.zip` (made unique if
    /// taken) and returns the archive's URL. The archive holds the folder itself at its root.
    public func zip(_ directory: URL, into destinationDirectory: URL) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let folderName = directory.lastPathComponent.isEmpty ? "Folder" : directory.lastPathComponent
        var destination = destinationDirectory.appendingPathComponent("\(folderName).zip")
        var counter = 2
        while files.fileExists(atPath: destination.path) {
            destination = destinationDirectory.appendingPathComponent("\(folderName)-\(counter).zip")
            counter += 1
        }

        // An app with unsaved changes in the folder writes them first.
        var coordinationError: NSError?
        var outcome: Result<Void, Error> = .failure(FolderArchiveError.archiveFailed)
        coordinator.coordinate(readingItemAt: directory, options: [], error: &coordinationError) { folder in
            outcome = Result { try writeArchive(of: folder, to: destination) }
        }
        if let coordinationError { throw coordinationError }
        try outcome.get()
        return destination
    }

    /// Reading the folder "for uploading" would also make a zip of it, but one that cannot be stopped.
    private func writeArchive(of folder: URL, to archive: URL) throws {
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--norsrc", "--keepParent", folder.path, archive.path]
        ditto.standardError = FileHandle.nullDevice
        try start(ditto)
        ditto.waitUntilExit()
        guard ditto.terminationReason == .exit, ditto.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: archive)
            throw FolderArchiveError.archiveFailed
        }
    }

    private func start(_ process: Process) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelled else { throw FolderArchiveError.archiveFailed }
        try process.run()
        self.process = process
    }
}

public enum FolderArchiveError: Error {
    case archiveFailed
}
