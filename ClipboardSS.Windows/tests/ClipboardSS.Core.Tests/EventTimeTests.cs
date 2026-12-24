using ClipboardSS.Core.Sync;

namespace ClipboardSS.Core.Tests;

/// <summary>The same cases are in EventTimeTests.swift and time_text_test.dart.</summary>
public sealed class EventTimeTests
{
    private static readonly DateTime Now = new(2026, 12, 24, 14, 5, 0, DateTimeKind.Local);

    private static string Text(DateTime time) => EventTime.Text(
        new DateTimeOffset(time),
        new DateTimeOffset(Now),
        clock: at => $"{at.Hour}:{at.Minute:00}",
        monthDay: at => $"Dec {at.Day}");

    [Fact]
    public void SaysWhenSomethingHappened()
    {
        Assert.Equal("just now", Text(Now));
        Assert.Equal("just now", Text(Now.AddSeconds(5)));
        Assert.Equal("just now", Text(Now.AddSeconds(-59)));
        Assert.Equal("1 min. ago", Text(Now.AddSeconds(-60)));
        Assert.Equal("59 min. ago", Text(Now.AddMinutes(-59)));
        Assert.Equal("13:05", Text(Now.AddMinutes(-60)));
        Assert.Equal("0:01", Text(new DateTime(2026, 12, 24, 0, 1, 0, DateTimeKind.Local)));
        Assert.Equal("yesterday, 23:59", Text(new DateTime(2026, 12, 23, 23, 59, 0, DateTimeKind.Local)));
        Assert.Equal("Dec 22, 23:59", Text(new DateTime(2026, 12, 22, 23, 59, 0, DateTimeKind.Local)));
    }

    [Theory]
    [InlineData(0, "0 bytes")]
    [InlineData(999, "999 bytes")]
    [InlineData(1000, "1 KB")]
    [InlineData(820_400, "820 KB")]
    [InlineData(999_600, "1.0 MB")]
    [InlineData(4_200_000, "4.2 MB")]
    [InlineData(88_000_000, "88 MB")]
    [InlineData(1_320_000_000, "1.3 GB")]
    public void SaysHowBigAFileIs(long bytes, string expected) =>
        Assert.Equal(expected, EventTime.ByteCountText(bytes));
}
