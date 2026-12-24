using ClipboardSS.App.Win32;

namespace ClipboardSS.Core.Tests;

/// <summary>Content that a source app marks private never reaches the history or another device.</summary>
public sealed class ClipboardPrivacyTests
{
    private static bool IsExcluded(params (string Format, byte[]? Data)[] clipboard)
    {
        var formats = clipboard.ToDictionary(entry => entry.Format, entry => entry.Data);
        return ClipboardPrivacy.IsExcluded(formats.ContainsKey, format => formats[format]);
    }

    [Theory]
    [InlineData("ExcludeClipboardContentFromMonitorProcessing")]
    [InlineData("Clipboard Viewer Ignore")]
    public void PresenceOfAMonitorExclusionFormatIsEnough(string format)
    {
        Assert.True(IsExcluded((format, null)));
        Assert.True(IsExcluded((format, [1, 0, 0, 0])));
    }

    [Theory]
    [InlineData("CanIncludeInClipboardHistory")]
    [InlineData("CanUploadToCloudClipboard")]
    public void PermissionFormatsExcludeOnlyWhenTheySayNo(string format)
    {
        Assert.True(IsExcluded((format, [0, 0, 0, 0])));
        Assert.False(IsExcluded((format, [1, 0, 0, 0])));
        Assert.True(IsExcluded((format, null)));
        Assert.True(IsExcluded((format, [1])));
    }

    [Fact]
    public void OneNoWinsAndUnmarkedContentIsCaptured()
    {
        Assert.True(IsExcluded(
            ("CanIncludeInClipboardHistory", [1, 0, 0, 0]),
            ("CanUploadToCloudClipboard", [0, 0, 0, 0])));
        Assert.False(IsExcluded(("Rich Text Format", null)));
        Assert.False(IsExcluded());
    }
}
