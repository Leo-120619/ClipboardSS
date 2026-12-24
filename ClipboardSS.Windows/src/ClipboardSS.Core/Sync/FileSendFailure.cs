using ClipboardSS.Core.Models;

namespace ClipboardSS.Core.Sync;

/// <summary>A file send that did not go through; the message is meant for the user.</summary>
public sealed class FileSendException(string message) : Exception(message);

/// <summary>The other device stopped the transfer (410).</summary>
public sealed class FileSendCancelledByReceiverException(string deviceName) : Exception($"Cancelled on {deviceName}.");

/// <summary>Turns the ways a file transfer can fail into words for the user.</summary>
public static class FileTransferFailure
{
    /// <summary>What it means when <paramref name="deviceName"/> answers a file request with an error.</summary>
    public static string Refusal(int statusCode, string? status, string deviceName) => (statusCode, status) switch
    {
        (401, "paused") => $"Sync is paused on {deviceName}.",
        (401, "unpaired") => $"{deviceName} is no longer paired with this device. Unpair it here, then pair again.",
        (401, _) => $"{deviceName} refused it: sync is paused there, or it is no longer paired with this device.",
        (400, "tooLarge") => $"There is not enough free space on {deviceName}.",
        (429, _) => $"{deviceName} is already receiving several files. Try again when they finish.",
        (503, "locked") => $"Paired devices are locked on {deviceName}. Unlock them there, then send the file again.",
        (404, _) => $"{deviceName} stopped receiving the file. Send it again.",
        (400, "badSize") or (422, "hashMismatch") => "The file changed while it was being sent. Send it again.",
        (422, _) or (400, "writeFailed") => $"{deviceName} could not save the file.",
        _ => $"{deviceName} could not accept the file (error {statusCode}).",
    };

    /// <summary>Why sending a file to <paramref name="deviceName"/> failed.</summary>
    public static string Sending(Exception error, string deviceName) => error switch
    {
        FileSendException or PeerNeedsUpdateException or PeerClockOutOfSyncException => error.Message,
        TimeoutException => $"{deviceName} did not answer in time. Send the file again.",
        _ => $"The connection to {deviceName} was lost. Open ClipboardSS on it, then send the file again.",
    };

    /// <summary>Why receiving a file failed, from <see cref="FileTransferProgress.Error"/>.</summary>
    public static string Receiving(string? error) => error switch
    {
        "idleTimeout" => "The other device stopped sending.",
        "hashMismatch" => "The file arrived damaged. Send it again.",
        _ => "The file could not be saved.",
    };
}
