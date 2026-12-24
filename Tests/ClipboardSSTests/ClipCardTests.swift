import ClipboardCore
import Foundation
import Testing
@testable import ClipboardSS

@MainActor
@Suite("Clip card")
struct ClipCardTests {
    @Test("a clip copied a moment ago, or by a clock that is ahead, says so", arguments: [0, 59, -120] as [TimeInterval])
    func newClip(age: TimeInterval) {
        #expect(metadata(age: age) == "Text • just now")
    }

    @Test("an older clip says how old it is")
    func olderClip() {
        #expect(metadata(age: 5 * 60).contains("5"))
    }

    private func metadata(age: TimeInterval) -> String {
        let now = Date()
        let clip = ClipItem(type: .text, createdAt: now.addingTimeInterval(-age), text: "a", previewText: "a", contentHash: "a")
        return ClipCard.metadata(for: clip, now: now)
    }
}
