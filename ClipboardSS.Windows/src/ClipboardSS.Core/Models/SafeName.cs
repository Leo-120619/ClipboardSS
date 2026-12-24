using System.Globalization;
using System.Text;

namespace ClipboardSS.Core.Models;

/// <summary>
/// Cleans names chosen on another device before they are stored or shown. Such a name could otherwise
/// carry line breaks or invisible characters, or use a right-to-left override to make a program look
/// like a document. The Mac and Flutter apps follow the same rule with the same test vectors.
/// </summary>
public static class SafeName
{
    public const string UnknownDevice = "Unknown device";
    public const string UnnamedFile = "file";
    /// <summary>Longest device name kept, in characters.</summary>
    public const int MaxDeviceLength = 64;
    /// <summary>
    /// Longest file name kept, in UTF-8 bytes. File systems allow 255; this leaves room for the
    /// " (2)" that avoids overwriting a file.
    /// </summary>
    public const int MaxFileBytes = 240;

    private static readonly HashSet<string> ReservedWindowsNames = new(
        ["CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
         "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"], StringComparer.OrdinalIgnoreCase);

    /// <summary>A device name on one line, without hidden characters.</summary>
    public static string Device(string? name)
    {
        var kept = new StringBuilder();
        var length = 0;
        var visible = false;
        var pendingSpace = false;
        foreach (var rune in Runes(name))
        {
            if (Rune.IsWhiteSpace(rune))
            {
                pendingSpace = true;
                continue;
            }
            if (IsHidden(rune)) continue;
            var space = pendingSpace && length > 0;
            if (length + (space ? 1 : 0) >= MaxDeviceLength) break;
            if (space)
            {
                kept.Append(' ');
                length++;
            }
            pendingSpace = false;
            kept.Append(rune.ToString());
            length++;
            visible |= rune.Value is not (0x200C or 0x200D);
        }
        return visible ? kept.ToString() : UnknownDevice;
    }

    /// <summary>
    /// A file name without any folder part or hidden characters, and without what Windows treats
    /// specially: <c>:</c> (an alternate data stream) and other invalid characters, trailing dots and
    /// spaces, and reserved names such as <c>CON.txt</c>.
    /// </summary>
    public static string File(string? name)
    {
        var leaf = new StringBuilder();
        foreach (var rune in Runes(name))
        {
            if (rune.Value is '/' or '\\') leaf.Clear();
            else if (rune.Value is (>= 0x09 and <= 0x0D) or 0x85 or 0x2028 or 0x2029) leaf.Append(' ');
            else if (rune.Value is not ('<' or '>' or ':' or '"' or '|' or '?' or '*') && !IsHidden(rune)) leaf.Append(rune.ToString());
        }
        // Once more after shortening, which can cut the name right behind a dot.
        var cleaned = Shorten(leaf.ToString().TrimEnd('.', ' ')).TrimEnd('.', ' ');
        if (string.IsNullOrWhiteSpace(cleaned)) return UnnamedFile;
        var stem = cleaned.Split('.', 2)[0].TrimEnd(' ');
        return ReservedWindowsNames.Contains(stem) ? "_" + cleaned : cleaned;
    }

    /// <summary>Cuts the name before its extension until it fits <see cref="MaxFileBytes"/>.</summary>
    private static string Shorten(string name)
    {
        if (Encoding.UTF8.GetByteCount(name) <= MaxFileBytes) return name;
        var dot = name.LastIndexOf('.');
        var extension = dot > 0 ? name[dot..] : "";
        // An "extension" this long is just part of the name.
        if (Encoding.UTF8.GetByteCount(extension) > 32) extension = "";
        var room = MaxFileBytes - Encoding.UTF8.GetByteCount(extension);
        var kept = new StringBuilder();
        foreach (var rune in name[..^extension.Length].EnumerateRunes())
        {
            room -= rune.Utf8SequenceLength;
            if (room < 0) break;
            kept.Append(rune.ToString());
        }
        return kept + extension;
    }

    /// <summary>The characters of <paramref name="text"/>, without unpaired surrogates.</summary>
    private static IEnumerable<Rune> Runes(string? text)
    {
        for (var index = 0; index < (text?.Length ?? 0);)
        {
            if (Rune.TryGetRuneAt(text!, index, out var rune))
            {
                yield return rune;
                index += rune.Utf16SequenceLength;
            }
            else
            {
                index++;
            }
        }
    }

    /// <summary>
    /// Control characters, direction overrides and characters with no width. Joiners (U+200C, U+200D)
    /// stay: emoji and several scripts need them.
    /// </summary>
    private static bool IsHidden(Rune rune) =>
        Rune.GetUnicodeCategory(rune) == UnicodeCategory.Control ||
        rune.Value is 0xAD or 0x61C or 0x180E or 0x200B or 0x200E or 0x200F or (>= 0x202A and <= 0x202E) or
            (>= 0x2060 and <= 0x206F) or 0xFEFF or (>= 0xFFF9 and <= 0xFFFB);
}
