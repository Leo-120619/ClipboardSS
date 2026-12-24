import Foundation

public struct ClipboardSnapshot: Equatable, Sendable {
    public var text: String?
    public var imageData: Data?
    /// True when the source app marked the item as concealed, transient or
    /// auto-generated (nspasteboard.org markers), e.g. a copied password.
    /// Such items must never be stored or synced.
    public var isSensitive: Bool

    public init(text: String?, imageData: Data?, isSensitive: Bool = false) {
        self.text = text
        self.imageData = imageData
        self.isSensitive = isSensitive
    }
}

public protocol PasteboardClient: AnyObject {
    func currentChangeCount() -> Int
    func readSnapshot() -> ClipboardSnapshot
    func clearContents()
    func writeText(_ text: String)
    func writeImageData(_ data: Data)
}

public enum ClipboardWriterError: Error, Equatable {
    case imageDataMissing(UUID)
}

public final class ClipboardWriter {
    private let pasteboard: PasteboardClient
    private let store: ClipStore

    public init(pasteboard: PasteboardClient, store: ClipStore) {
        self.pasteboard = pasteboard
        self.store = store
    }

    public func copy(_ clip: ClipItem) throws {
        switch clip.type {
        case .text:
            pasteboard.clearContents()
            pasteboard.writeText(clip.text ?? "")
        case .image:
            // Read first: if that fails, the clipboard keeps what it has.
            let url = clip.resolvedImageURL(baseDirectory: store.storageDirectory)
            guard let data = try? Data(contentsOf: url) else {
                throw ClipboardWriterError.imageDataMissing(clip.id)
            }
            pasteboard.clearContents()
            pasteboard.writeImageData(data)
        }

        try store.markCopied(clip.id)
    }
}

public final class ClipboardMonitor {
    private let pasteboard: PasteboardClient
    private let store: ClipStore
    private let changeCountAtStart: Int
    private var lastChangeCount: Int?
    /// The change count whose capture already failed once; its next failure is final.
    private var retriedChangeCount: Int?

    public init(pasteboard: PasteboardClient, store: ClipStore) {
        self.pasteboard = pasteboard
        self.store = store
        changeCountAtStart = pasteboard.currentChangeCount()
    }

    /// Treats the pasteboard's current contents as already seen, so the next
    /// `poll()` does not record them. Used when the app itself writes to the
    /// pasteboard (a received clip, a copy from history, a snippet paste).
    public func ignoreCurrentChange() {
        lastChangeCount = pasteboard.currentChangeCount()
    }

    /// Records a new local copy and returns its clip, or nil when the
    /// pasteboard has not changed, the change was the app's own write, or the
    /// item is sensitive or empty. Only the returned clip should be broadcast.
    /// What was copied before the app started is recorded too, but not returned:
    /// sending it would replace every device's clipboard with each start.
    /// A change whose capture throws is retried once on the next poll, then dropped.
    @discardableResult
    public func poll() throws -> ClipItem? {
        let currentChangeCount = pasteboard.currentChangeCount()
        guard currentChangeCount != lastChangeCount else {
            return nil
        }

        let previousChangeCount = lastChangeCount
        lastChangeCount = currentChangeCount
        do {
            let clip = try capture(pasteboard.readSnapshot())
            return currentChangeCount == changeCountAtStart ? nil : clip
        } catch {
            if retriedChangeCount != currentChangeCount {
                retriedChangeCount = currentChangeCount
                lastChangeCount = previousChangeCount
            }
            throw error
        }
    }

    private func capture(_ snapshot: ClipboardSnapshot) throws -> ClipItem? {
        guard !snapshot.isSensitive else {
            return nil
        }

        if let imageData = snapshot.imageData, !imageData.isEmpty {
            return try store.addImageData(imageData, fileExtension: "png", previewText: "Image")
        }

        if let text = snapshot.text, !text.isEmpty {
            return try store.addText(text)
        }
        return nil
    }
}
