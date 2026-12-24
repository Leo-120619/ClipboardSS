import AppKit
import ClipboardCore
import Foundation
import Testing
@testable import ClipboardSS

@Suite("Text snippets")
struct TextSnippetTests {
    @Test("snippets with shortcuts round-trip through the store")
    func snippetsRoundTrip() throws {
        let suiteName = "TextSnippetTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = TextSnippetStore(defaults: defaults)
        let optionL = KeyboardShortcut(keyCode: 37, modifiers: [.option])
        let snippets = [
            TextSnippet(name: "Name", text: "Leonardo", shortcut: optionL),
            TextSnippet(name: "No shortcut", text: "hello")
        ]

        store.save(snippets)

        let loaded = store.load()
        #expect(loaded == snippets)
        #expect(loaded[0].shortcut == optionL)
        #expect(loaded[0].shortcut?.displayName == "Option + L")
        #expect(loaded[1].shortcut == nil)
    }

    @Test("an empty store loads no snippets")
    func emptyStoreLoadsNothing() throws {
        let suiteName = "TextSnippetTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(TextSnippetStore(defaults: defaults).load().isEmpty)
    }

    @Test("only snippets with both text and a shortcut become hot keys")
    func hotKeysSkipIncompleteSnippets() {
        let optionL = KeyboardShortcut(keyCode: 37, modifiers: [.option])
        let optionJ = KeyboardShortcut(keyCode: 38, modifiers: [.option])
        let ready = TextSnippet(name: "Name", text: "Leonardo", shortcut: optionL)
        let snippets = [
            ready,
            TextSnippet(name: "No text", text: "", shortcut: optionJ),
            TextSnippet(name: "No shortcut", text: "hello")
        ]

        #expect(TextSnippet.hotKeys(for: snippets) == [SnippetHotKey(id: ready.id, shortcut: optionL)])
    }

    @Test("restore only happens when nobody else wrote to the pasteboard")
    func restoreDecision() {
        #expect(SnippetPaster.shouldRestore(currentChangeCount: 5, writtenChangeCount: 5))
        #expect(!SnippetPaster.shouldRestore(currentChangeCount: 6, writtenChangeCount: 5))
        #expect(!SnippetPaster.shouldRestore(currentChangeCount: 5, writtenChangeCount: nil))
    }

    @Test("file promises are not saved or restored")
    func promisedTypesAreSkipped() {
        #expect(SnippetPaster.isPromisedType(NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url")))
        #expect(SnippetPaster.isPromisedType(NSPasteboard.PasteboardType("NSFilesPromisePboardType")))
        #expect(!SnippetPaster.isPromisedType(.string))
        #expect(!SnippetPaster.isPromisedType(.fileURL))
    }
}

@MainActor
@Suite("Snippet paster")
struct SnippetPasterTests {
    @Test("pastes the snippet after modifiers are released and restores the clipboard")
    func pastesThenRestores() {
        let fixture = SnippetPasterFixture(clipboard: "original")
        defer { fixture.release() }
        fixture.modifiersDown = true

        fixture.paster.paste("snippet")

        #expect(fixture.clipboard == "snippet")
        #expect(fixture.ignoredWrites == 1)
        fixture.advance(by: SnippetPaster.modifierReleaseTimeout / 2)
        #expect(fixture.pasteCount == 0, "Command-V must wait for the hot key's modifiers")

        fixture.modifiersDown = false
        fixture.advance(by: SnippetPaster.modifierPollInterval)
        #expect(fixture.pasteCount == 1)
        #expect(fixture.clipboard == "snippet", "pasteboard still holds the snippet when Command-V goes out")

        fixture.advance(by: SnippetPaster.restoreDelay / 2)
        #expect(fixture.clipboard == "snippet", "the other app gets time to read it")
        fixture.advance(by: SnippetPaster.restoreDelay / 2)
        #expect(fixture.clipboard == "original")
        #expect(fixture.ignoredWrites == 2)
        #expect(fixture.pasteCount == 1)
    }

    @Test("marks the snippet write as transient so clipboard managers skip it")
    func snippetWriteIsTransient() {
        let fixture = SnippetPasterFixture()
        defer { fixture.release() }

        fixture.paster.paste("snippet")

        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        #expect(fixture.pasteboard.types?.contains(transient) == true)
        #expect(fixture.clipboard == "snippet")
    }

    @Test("sends Command-V anyway once the modifier wait times out")
    func timesOutModifierWait() {
        let fixture = SnippetPasterFixture()
        defer { fixture.release() }
        fixture.modifiersDown = true

        fixture.paster.paste("snippet")

        fixture.advance(by: SnippetPaster.modifierReleaseTimeout - 0.1)
        #expect(fixture.pasteCount == 0)
        fixture.advance(by: 0.2)
        #expect(fixture.pasteCount == 1)
    }

    @Test("leaves a copy the user made during the paste alone")
    func userCopyIsNotOverwritten() {
        let fixture = SnippetPasterFixture(clipboard: "original")
        defer { fixture.release() }

        fixture.paster.paste("snippet")
        fixture.advance(by: SnippetPaster.modifierPollInterval)
        #expect(fixture.pasteCount == 1)
        fixture.clipboard = "user copy"

        fixture.advance(by: SnippetPaster.restoreDelay * 2)
        #expect(fixture.clipboard == "user copy")
        #expect(fixture.ignoredWrites == 1, "the user's copy must stay visible to the clipboard monitor")
    }

    @Test("two quick pastes restore the clipboard from before the first")
    func quickPastesKeepOriginal() {
        let fixture = SnippetPasterFixture(clipboard: "original")
        defer { fixture.release() }

        fixture.paster.paste("first")
        fixture.advance(by: SnippetPaster.modifierPollInterval)
        #expect(fixture.pasteCount == 1)
        fixture.advance(by: SnippetPaster.restoreDelay / 2)
        fixture.paster.paste("second")
        fixture.advance(by: SnippetPaster.modifierPollInterval)
        #expect(fixture.pasteCount == 2)

        // The first paste would have restored by now.
        fixture.advance(by: SnippetPaster.restoreDelay * 0.75)
        #expect(fixture.clipboard == "second")
        fixture.advance(by: SnippetPaster.restoreDelay / 4)
        #expect(fixture.clipboard == "original")
    }

    @Test("a second snippet press before Command-V goes out keeps the original clipboard")
    func secondSnippetPasteKeepsOriginalClipboard() {
        let fixture = SnippetPasterFixture(clipboard: "original")
        defer { fixture.release() }
        fixture.modifiersDown = true

        // Both presses land while the hot key's modifiers are still held, so the
        // first paste is still waiting and no restore is scheduled yet.
        fixture.paster.paste("first")
        fixture.paster.paste("second")
        fixture.modifiersDown = false

        fixture.advance(by: SnippetPaster.modifierPollInterval)
        #expect(fixture.pasteCount == 1)
        #expect(fixture.clipboard == "second")
        fixture.advance(by: SnippetPaster.restoreDelay)
        #expect(fixture.clipboard == "original")
    }
}

@MainActor
private final class SnippetPasterFixture {
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("SnippetPasterTests-\(UUID().uuidString)"))
    private(set) var paster: SnippetPaster!
    var modifiersDown = false
    private(set) var pasteCount = 0
    private(set) var ignoredWrites = 0
    /// The paster's time. It only moves in `advance`, so a busy machine cannot make a test fail.
    private var now = Date(timeIntervalSinceReferenceDate: 0)
    private var scheduled: [(due: Date, work: DispatchWorkItem)] = []

    var clipboard: String? {
        get { pasteboard.string(forType: .string) }
        set {
            pasteboard.clearContents()
            pasteboard.setString(newValue ?? "", forType: .string)
        }
    }

    init(clipboard: String? = nil) {
        if let clipboard { self.clipboard = clipboard }
        paster = SnippetPaster(
            pasteboard: pasteboard,
            sendPaste: { [unowned self] in pasteCount += 1 },
            modifiersAreDown: { [unowned self] in modifiersDown },
            now: { [unowned self] in now },
            runAfter: { [unowned self] delay, work in scheduled.append((now.addingTimeInterval(delay), work)) }
        )
        paster.onPasteboardWritten = { [unowned self] in ignoredWrites += 1 }
    }

    func release() {
        pasteboard.releaseGlobally()
    }

    /// Lets `interval` pass, running what comes due on the way.
    func advance(by interval: TimeInterval) {
        // Fractions of a second do not add up exactly.
        let end = now.addingTimeInterval(interval + 0.000_001)
        while let next = scheduled.indices.min(by: { scheduled[$0].due < scheduled[$1].due }), scheduled[next].due <= end {
            let (due, work) = scheduled.remove(at: next)
            now = due
            work.perform()
        }
        now = end
    }
}
