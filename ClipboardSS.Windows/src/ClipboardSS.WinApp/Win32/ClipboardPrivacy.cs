using System.Buffers.Binary;

namespace ClipboardSS.App.Win32;

// Formats an app adds to the clipboard to keep its content out of clipboard managers; password
// managers set them. Kept free of Windows-only dependencies so
// ClipboardSS.Core.Tests/ClipboardPrivacyTests.cs can link this file. The Flutter app applies the
// same rule in clipboard_companion/windows/runner/clipboard_service.cpp.

internal static class ClipboardPrivacy
{
    /// <summary>Any data in one of these formats means "not for clipboard monitors".</summary>
    public static readonly IReadOnlyList<string> PresenceFormats =
        ["ExcludeClipboardContentFromMonitorProcessing", "Clipboard Viewer Ignore"];

    /// <summary>
    /// These hold a DWORD: zero means "keep out of the clipboard history" and "do not sync to other
    /// devices". ClipboardSS does both with whatever it captures, so either one excludes the content.
    /// </summary>
    public static readonly IReadOnlyList<string> PermissionFormats =
        ["CanIncludeInClipboardHistory", "CanUploadToCloudClipboard"];

    public static bool IsExcluded(Func<string, bool> isAvailable, Func<string, byte[]?> read) =>
        PresenceFormats.Any(isAvailable)
        || PermissionFormats.Any(format => isAvailable(format) && !IsPermitted(read(format)));

    // A flag that cannot be read counts as "no": the source app did mark this content.
    private static bool IsPermitted(byte[]? value) =>
        value is { Length: >= sizeof(uint) } && BinaryPrimitives.ReadUInt32LittleEndian(value) != 0;
}
