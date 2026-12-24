using System.Text;
using ClipboardSS.Core.Models;

namespace ClipboardSS.Core.Tests;

/// <summary>The same vectors are pinned in safe_name_test.dart and SafeNameTests.swift.</summary>
public sealed class SafeNameTests
{
    [Theory]
    [InlineData("Kitchen iPad", "Kitchen iPad")]
    [InlineData("  Kitchen\t\r\n iPad  ", "Kitchen iPad")]
    [InlineData("Phone\u0000\u0007\u009B!", "Phone!")]
    [InlineData("\u202Egnp.exe\u202C", "gnp.exe")]
    [InlineData("A\u200B\u2060\uFEFFB", "AB")]
    [InlineData("Line\u2028Break\u00A0Here", "Line Break Here")]
    [InlineData("\U0001F469\u200D\U0001F4BB Laptop", "\U0001F469\u200D\U0001F4BB Laptop")]
    [InlineData("", "Unknown device")]
    [InlineData(null, "Unknown device")]
    [InlineData(" \u200D\u202E\n", "Unknown device")]
    public void DeviceNamesKeepOneReadableLine(string? name, string expected) =>
        Assert.Equal(expected, SafeName.Device(name));

    [Fact]
    public void LongDeviceNamesAreCutBetweenCharacters()
    {
        Assert.Equal(new string('x', 64), SafeName.Device(new string('x', 100)));
        Assert.Equal(Repeat("\U0001F600", 64), SafeName.Device(Repeat("\U0001F600", 70)));
        Assert.Equal(new string('x', 63), SafeName.Device(new string('x', 63) + " y"));
        Assert.Equal("Phone", SafeName.Device("Pho\ud800ne"));
    }

    [Theory]
    [InlineData("report.pdf", "report.pdf")]
    [InlineData("Shot 3.45\u202FPM  (1).png", "Shot 3.45\u202FPM  (1).png")]
    [InlineData("../../etc/passwd", "passwd")]
    [InlineData(@"C:\temp\a.txt", "a.txt")]
    [InlineData("invoice\u202Efdp.exe", "invoicefdp.exe")]
    [InlineData("two\nlines.txt", "two lines.txt")]
    [InlineData(".gitignore", ".gitignore")]
    [InlineData("", "file")]
    [InlineData("..", "file")]
    [InlineData("folder/", "file")]
    [InlineData("CON", "_CON")]
    [InlineData("nul.txt", "_nul.txt")]
    [InlineData("com1.tar.gz", "_com1.tar.gz")]
    [InlineData("console.txt", "console.txt")]
    [InlineData("a.txt:evil.exe", "a.txtevil.exe")]
    [InlineData("trailing. . ", "trailing")]
    [InlineData("???", "file")]
    public void FileNamesLoseFoldersAndHiddenCharacters(string name, string expected) =>
        Assert.Equal(expected, SafeName.File(name));

    [Fact]
    public void LongFileNamesKeepTheirExtension()
    {
        var name = SafeName.File(new string('é', 200) + ".pdf");
        Assert.Equal(new string('é', 118) + ".pdf", name);
        Assert.Equal(240, Encoding.UTF8.GetByteCount(name));
        Assert.Equal("a." + new string('b', 238), SafeName.File("a." + new string('b', 400)));
    }

    [Fact]
    public void ANameIsStillSafeAfterItWasCut()
    {
        // Windows drops a dot at the end when it creates the file, but not when it marks it as downloaded.
        var program = new string('a', 235) + ".exe";
        Assert.Equal(program, SafeName.File(program + "." + new string('b', 100)));
        Assert.Equal("_CON", SafeName.File("CON" + new string(' ', 300) + "x"));
        Assert.Equal("file", SafeName.File(new string(' ', 300) + "x"));
    }

    [Fact]
    public void PeersAndPairedDevicesAlwaysHoldACleanName()
    {
        const string raw = "Phone\n\u202Eevil";
        Assert.Equal("Phone evil", new Peer(Guid.NewGuid(), raw, "10.0.0.2", 51888).Name);
        Assert.Equal("Phone evil", new PairedDevice(Guid.NewGuid(), raw).Name);
        Assert.Equal("Phone evil", (new PairedDevice(Guid.NewGuid(), "x") with { Name = raw }).Name);
    }

    private static string Repeat(string text, int count) => string.Concat(Enumerable.Repeat(text, count));
}
