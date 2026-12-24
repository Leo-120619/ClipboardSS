import Foundation
import Testing
@testable import ClipboardCore

/// The same cases are in SyncCoreTests.cs and file_sender_test.dart.
@Suite("File transfer failures")
struct FileTransferFailureTests {
    @Test("a refused file is explained", arguments: [
        (401, "paused", "Sync is paused on Mac."),
        (401, "unpaired", "Mac is no longer paired with this device. Unpair it here, then pair again."),
        (401, nil, "Mac refused it: sync is paused there, or it is no longer paired with this device."),
        (400, "tooLarge", "There is not enough free space on Mac."),
        (400, "badSize", "The file changed while it was being sent. Send it again."),
        (422, "hashMismatch", "The file changed while it was being sent. Send it again."),
        (422, "error", "Mac could not save the file."),
        (400, "writeFailed", "Mac could not save the file."),
        (404, "unknown", "Mac stopped receiving the file. Send it again."),
        (429, nil, "Mac is already receiving several files. Try again when they finish."),
        (503, "locked", "Paired devices are locked on Mac. Unlock them there, then send the file again."),
        (500, nil, "Mac could not accept the file (error 500)."),
    ] as [(Int, String?, String)])
    func refusals(statusCode: Int, status: String?, expected: String) {
        #expect(FileTransferFailure.refusal(statusCode: statusCode, status: status, deviceName: "Mac") == expected)
    }

    @Test("a lost connection and a timeout say what to do next")
    func connectionErrors() {
        #expect(FileTransferFailure.sending(URLError(.timedOut), deviceName: "Phone")
            == "Phone did not answer in time. Send the file again.")
        #expect(FileTransferFailure.sending(URLError(.networkConnectionLost), deviceName: "Phone")
            == "The connection to Phone was lost. Open ClipboardSS on it, then send the file again.")
        #expect(FileTransferFailure.sending(FileSendError.fileUnreadable, deviceName: "Phone")
            == "The file could not be read.")
    }
}
