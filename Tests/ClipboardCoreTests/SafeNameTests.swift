import Foundation
import Testing
@testable import ClipboardCore

/// The same vectors are pinned in safe_name_test.dart and SafeNameTests.cs.
@Suite("SafeName")
struct SafeNameTests {
    @Test("device names keep one readable line", arguments: [
        ("Kitchen iPad", "Kitchen iPad"),
        ("  Kitchen\t\r\n iPad  ", "Kitchen iPad"),
        ("Phone\u{0}\u{7}\u{9B}!", "Phone!"),
        ("\u{202E}gnp.exe\u{202C}", "gnp.exe"),
        ("A\u{200B}\u{2060}\u{FEFF}B", "AB"),
        ("Line\u{2028}Break\u{A0}Here", "Line Break Here"),
        ("\u{1F469}\u{200D}\u{1F4BB} Laptop", "\u{1F469}\u{200D}\u{1F4BB} Laptop"),
        ("", "Unknown device"),
        (" \u{200D}\u{202E}\n", "Unknown device"),
    ])
    func deviceNames(name: String, expected: String) {
        #expect(SafeName.device(name) == expected)
    }

    @Test("long device names are cut between characters")
    func longDeviceNames() {
        #expect(SafeName.device(String(repeating: "x", count: 100)) == String(repeating: "x", count: 64))
        #expect(SafeName.device(String(repeating: "\u{1F600}", count: 70)) == String(repeating: "\u{1F600}", count: 64))
        #expect(SafeName.device(String(repeating: "x", count: 63) + " y") == String(repeating: "x", count: 63))
    }

    @Test("file names lose folders and hidden characters", arguments: [
        ("report.pdf", "report.pdf"),
        // macOS puts a narrow no-break space in screenshot names: keep it.
        ("Shot 3.45\u{202F}PM  (1).png", "Shot 3.45\u{202F}PM  (1).png"),
        ("../../etc/passwd", "passwd"),
        ("C:\\temp\\a.txt", "a.txt"),
        ("invoice\u{202E}fdp.exe", "invoicefdp.exe"),
        ("two\nlines.txt", "two lines.txt"),
        (".gitignore", ".gitignore"),
        ("", "file"),
        ("..", "file"),
        ("folder/", "file"),
        // A combining mark after the slash does not hide it.
        ("..\u{2F}\u{301}x.txt", "\u{301}x.txt"),
    ])
    func fileNames(name: String, expected: String) {
        #expect(SafeName.file(name) == expected)
    }

    @Test("long file names keep their extension and fit the file system")
    func longFileNames() {
        let name = SafeName.file(String(repeating: "\u{E9}", count: 200) + ".pdf")
        #expect(name == String(repeating: "\u{E9}", count: 118) + ".pdf")
        #expect(name.utf8.count == 240)
        #expect(SafeName.file(String(repeating: " ", count: 300) + "x") == "file")
        #expect(SafeName.file("a." + String(repeating: "b", count: 400)) == "a." + String(repeating: "b", count: 238))
    }

    @Test("peers and paired devices always hold a clean name")
    func modelsAreClean() throws {
        let raw = "Phone\n\u{202E}evil"
        #expect(Peer(id: UUID(), name: raw, host: "10.0.0.2", port: 51888).name == "Phone evil")
        #expect(PairedDevice(id: UUID(), name: raw).name == "Phone evil")
        let stored = try JSONSerialization.data(withJSONObject: ["id": UUID().uuidString, "name": raw])
        #expect(try JSONDecoder().decode(PairedDevice.self, from: stored).name == "Phone evil")
    }
}
