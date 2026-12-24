using System.Globalization;

namespace ClipboardSS.Core.Sync;

/// <summary>Times and sizes the way the Devices window says them.</summary>
public static class EventTime
{
    /// <summary>
    /// When something happened: "just now", "5 min. ago", "2:05 PM", "yesterday, 2:05 PM", "Dec 3, 2:05 PM".
    /// </summary>
    /// <param name="clock">Formats a time for the user's locale.</param>
    /// <param name="monthDay">Formats a date without its year for the user's locale.</param>
    public static string Text(
        DateTimeOffset time,
        DateTimeOffset now,
        Func<DateTime, string> clock,
        Func<DateTime, string> monthDay)
    {
        var elapsed = now - time;
        if (elapsed.TotalSeconds < 60) return "just now";
        if (elapsed.TotalMinutes < 60) return $"{(int)elapsed.TotalMinutes} min. ago";
        var local = time.LocalDateTime;
        var today = now.LocalDateTime.Date;
        if (local.Date == today) return clock(local);
        return local.Date == today.AddDays(-1)
            ? $"yesterday, {clock(local)}"
            : $"{monthDay(local)}, {clock(local)}";
    }

    /// <summary>"820 KB", "4.2 MB", "1.3 GB".</summary>
    public static string ByteCountText(long bytes)
    {
        if (bytes < 1000) return $"{bytes} bytes";
        string[] units = ["KB", "MB", "GB", "TB"];
        var value = bytes / 1000.0;
        var unit = 0;
        while (value >= 999.5 && unit < units.Length - 1)
        {
            value /= 1000;
            unit++;
        }
        return value.ToString(value < 10 && unit > 0 ? "0.0" : "0", CultureInfo.InvariantCulture) + " " + units[unit];
    }
}
