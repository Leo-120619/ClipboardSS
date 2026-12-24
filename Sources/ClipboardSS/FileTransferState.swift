import Foundation
import ClipboardCore

/// Files dropped onto the window that need a destination device chosen (more than one
/// reachable paired device). Presented as a picker sheet.
struct PendingSend: Identifiable, Equatable {
    let id = UUID()
    let files: [URL]
    /// Outbox drops (`AppModel.shareKey`) this picker offers. Only these are sent or discarded when it
    /// closes; drops that arrive while it is open wait for the next offer.
    var shareDrops: [String] = []

    var isShare: Bool { !shareDrops.isEmpty }
}

/// Thread-safe cancellation flag polled by `FileSender.sendFile(isCancelled:)`.
final class CancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}

/// Mutable bridge for receiver events. The `FileReceiver` is created before the
/// `AppModel`, so the handler is set once the model exists. Thread-safe because events
/// arrive off the main actor.
final class FileTransferEventSink: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (FileTransferReceiveEvent) -> Void)?

    func setHandler(_ handler: @escaping @Sendable (FileTransferReceiveEvent) -> Void) {
        lock.lock(); self.handler = handler; lock.unlock()
    }

    func emit(_ event: FileTransferReceiveEvent) {
        lock.lock(); let handler = self.handler; lock.unlock()
        handler?(event)
    }
}
