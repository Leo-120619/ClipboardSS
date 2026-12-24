import Foundation

/// Why receiving a file ended without it.
public enum FileReceiveFailure: Sendable, Equatable {
    /// Its sender went quiet.
    case abandoned
    case damaged
    case notSaved

    public var message: String {
        switch self {
        case .abandoned: return "The other device stopped sending."
        case .damaged: return "The file arrived damaged. Send it again."
        case .notSaved: return "The file could not be saved."
        }
    }
}

/// Turns the ways a file send can fail into words for the user.
public enum FileTransferFailure {
    /// What it means when `deviceName` answers a file request with an error.
    public static func refusal(statusCode: Int, status: String?, deviceName: String) -> String {
        switch (statusCode, status ?? "") {
        case (401, "paused"):
            return "Sync is paused on \(deviceName)."
        case (401, "unpaired"):
            return "\(deviceName) is no longer paired with this device. Unpair it here, then pair again."
        case (401, _):
            return "\(deviceName) refused it: sync is paused there, or it is no longer paired with this device."
        case (400, "tooLarge"):
            return "There is not enough free space on \(deviceName)."
        case (429, _):
            return "\(deviceName) is already receiving several files. Try again when they finish."
        case (503, "locked"):
            return "Paired devices are locked on \(deviceName). Unlock them there, then send the file again."
        case (404, _):
            return "\(deviceName) stopped receiving the file. Send it again."
        case (400, "badSize"), (422, "hashMismatch"):
            return "The file changed while it was being sent. Send it again."
        case (422, _), (400, "writeFailed"):
            return "\(deviceName) could not save the file."
        default:
            return "\(deviceName) could not accept the file (error \(statusCode))."
        }
    }

    /// Why sending a file to `deviceName` failed.
    public static func sending(_ error: Error, deviceName: String) -> String {
        if let error = error as? FileSendError { return error.localizedDescription }
        if (error as? URLError)?.code == .timedOut {
            return "\(deviceName) did not answer in time. Send the file again."
        }
        return "The connection to \(deviceName) was lost. Open ClipboardSS on it, then send the file again."
    }
}
