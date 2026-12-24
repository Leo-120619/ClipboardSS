import Foundation

/// Cleans names chosen on another device before they are stored or shown. Such a name could
/// otherwise carry line breaks or invisible characters, or use a right-to-left override to make a
/// program look like a document.
///
/// The Flutter and Windows apps follow the same rule with the same test vectors.
public enum SafeName {
    public static let unknownDevice = "Unknown device"
    public static let unnamedFile = "file"
    /// Longest device name kept, in Unicode scalars.
    public static let maxDeviceLength = 64
    /// Longest file name kept, in UTF-8 bytes. File systems allow 255; this leaves room for the
    /// " (2)" that avoids overwriting a file.
    public static let maxFileBytes = 240

    /// A device name on one line, without hidden characters.
    public static func device(_ name: String) -> String {
        var kept = String.UnicodeScalarView()
        var length = 0
        var isVisible = false
        var pendingSpace = false
        for scalar in name.unicodeScalars {
            if scalar.properties.isWhitespace {
                pendingSpace = true
                continue
            }
            if isHidden(scalar) { continue }
            let needsSpace = pendingSpace && length > 0
            if length + (needsSpace ? 1 : 0) >= maxDeviceLength { break }
            if needsSpace {
                kept.append(" ")
                length += 1
            }
            pendingSpace = false
            kept.append(scalar)
            length += 1
            if scalar.value != 0x200C && scalar.value != 0x200D { isVisible = true }
        }
        return isVisible ? String(kept) : unknownDevice
    }

    /// A file name without any folder part or hidden characters.
    public static func file(_ name: String) -> String {
        // Scalars, not Characters: a combining mark after "/" would hide the separator.
        var leaf = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            switch scalar.value {
            case 0x2F, 0x5C:
                leaf = String.UnicodeScalarView()
            case 0x09...0x0D, 0x85, 0x2028, 0x2029:
                leaf.append(" ")
            default:
                if !isHidden(scalar) { leaf.append(scalar) }
            }
        }
        let cleaned = String(leaf)
        let isBlank = cleaned.unicodeScalars.allSatisfy { $0.properties.isWhitespace }
        if isBlank || cleaned == "." || cleaned == ".." { return unnamedFile }
        return shorten(cleaned)
    }

    /// Cuts the name before its extension until it fits `maxFileBytes`.
    private static func shorten(_ name: String) -> String {
        guard name.utf8.count > maxFileBytes else { return name }
        let scalars = name.unicodeScalars
        var stem = scalars[...]
        var fileExtension = ""
        if let dot = scalars.lastIndex(of: "."), dot > scalars.startIndex {
            let candidate = String(scalars[dot...])
            // An "extension" this long is just part of the name.
            if candidate.utf8.count <= 32 {
                stem = scalars[..<dot]
                fileExtension = candidate
            }
        }
        var room = maxFileBytes - fileExtension.utf8.count
        var kept = String.UnicodeScalarView()
        for scalar in stem {
            room -= UTF8.width(scalar)
            if room < 0 { break }
            kept.append(scalar)
        }
        return String(kept) + fileExtension
    }

    /// Control characters, direction overrides and characters with no width. Joiners
    /// (U+200C, U+200D) stay: emoji and several scripts need them.
    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x1F, 0x7F...0x9F, 0xAD, 0x61C, 0x180E, 0x200B, 0x200E, 0x200F,
             0x202A...0x202E, 0x2060...0x206F, 0xFEFF, 0xFFF9...0xFFFB:
            return true
        default:
            return false
        }
    }
}
