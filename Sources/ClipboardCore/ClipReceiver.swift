import Foundation

public enum ReceiveResult: Equatable, Sendable {
    case added(ClipItem)
    case duplicate
}

/// Which clip each device sent last. Every copy travels on its own, so a large picture can arrive after
/// the text that was copied next. It is still a clip to list, but must not replace that text on the clipboard.
private struct ClipOrder {
    /// No request takes longer to arrive. A clip that seems older than this was not overtaken: the clock
    /// of its device was set back.
    private static let longestDelay: TimeInterval = 15

    private var newest: [UUID: Date] = [:]

    /// Whether nothing the device sent later has arrived before this clip.
    mutating func isNewest(from deviceId: UUID, sentAt: Date) -> Bool {
        let delay = newest[deviceId]?.timeIntervalSince(sentAt) ?? 0
        guard delay <= 0 || delay > Self.longestDelay else { return false }
        newest[deviceId] = sentAt
        return true
    }
}

@MainActor
public final class ClipReceiver {
    private let store: ClipStore
    private let pasteboard: PasteboardClient
    /// Told to skip the pasteboard change each receive makes, so a received
    /// clip is not captured again as a local copy and echoed back.
    private let monitor: ClipboardMonitor?
    private var order = ClipOrder()

    public init(store: ClipStore, pasteboard: PasteboardClient, monitor: ClipboardMonitor? = nil) {
        self.store = store
        self.pasteboard = pasteboard
        self.monitor = monitor
    }

    /// Lists the clip and puts it on the pasteboard, there only if no newer one from its device came first.
    public func receive(_ payload: ClipPayload, from deviceId: UUID, sentAt: Date) throws -> ReceiveResult {
        let knownIds = Set(store.items.map(\.id))
        let clip: ClipItem
        let write: (PasteboardClient) -> Void

        switch payload.type {
        case .text:
            guard let text = payload.text else {
                throw NSError(domain: "ClipReceiver", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing text payload"])
            }
            clip = try store.addText(text)
            write = { $0.writeText(text) }

        case .image:
            guard let base64 = payload.imageBase64, let data = Data(base64Encoded: base64) else {
                throw NSError(domain: "ClipReceiver", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing or invalid image payload"])
            }
            guard ImageDataValidator.isDecodableImage(data) else {
                throw NSError(domain: "ClipReceiver", code: 3, userInfo: [NSLocalizedDescriptionKey: "Image payload is not a decodable image"])
            }
            let ext = payload.imageExtension ?? "png"
            clip = try store.addImageData(data, fileExtension: ext, previewText: payload.previewText)
            write = { $0.writeImageData(data) }
        }

        if order.isNewest(from: deviceId, sentAt: sentAt) {
            pasteboard.clearContents()
            write(pasteboard)
            monitor?.ignoreCurrentChange()
        }
        return knownIds.contains(clip.id) ? .duplicate : .added(clip)
    }
}
