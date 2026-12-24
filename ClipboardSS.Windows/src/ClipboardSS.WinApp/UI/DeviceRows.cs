using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Globalization;
using ClipboardSS.Core.Models;
using ClipboardSS.Core.Sync;

namespace ClipboardSS.App.UI;

// What the Devices window says, without any WPF, so that it can be tested on every platform.

/// <summary>How a text or icon is meant; the XAML picks the colour for the theme in use.</summary>
public enum Tone { Muted, Good, Warning, Bad }

/// <summary>
/// One row of a list. It is changed in place: the list keeps its scroll position, its focus and an open menu
/// while devices and transfers change underneath.
/// </summary>
public abstract class Row<T> : INotifyPropertyChanged
{
    public event PropertyChangedEventHandler? PropertyChanged;
    public T Value { get; private set; } = default!;
    protected DateTimeOffset Now { get; private set; }

    /// <param name="now">What times such as "5 min. ago" count from.</param>
    public void Show(T value, DateTimeOffset now)
    {
        Value = value;
        Now = now;
        OnShown();
        // No name means that every property may have changed.
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(null));
    }

    protected virtual void OnShown() { }

    /// <summary>What a screen reader calls the row.</summary>
    public abstract override string ToString();

    protected string When(DateTimeOffset time) => EventTime.Text(time, Now, Clock, MonthDay);
    protected static string Clock(DateTime time) => time.ToString("t", CultureInfo.CurrentCulture);

    private static string MonthDay(DateTime time)
    {
        var format = CultureInfo.CurrentCulture.DateTimeFormat;
        return time.ToString(format.MonthDayPattern.Replace("MMMM", "MMM", StringComparison.Ordinal), format);
    }
}

public static class Rows
{
    /// <summary>
    /// Makes <paramref name="rows"/> show <paramref name="values"/>. A value whose <paramref name="key"/> is
    /// there already keeps its row.
    /// </summary>
    public static void Show<TRow, T>(
        this ObservableCollection<TRow> rows, IReadOnlyList<T> values, Func<T, object> key, DateTimeOffset now)
        where TRow : Row<T>, new()
    {
        var keys = values.Select(key).ToHashSet();
        foreach (var gone in rows.Where(row => !keys.Contains(key(row.Value))).ToArray()) rows.Remove(gone);
        for (var index = 0; index < values.Count; index++)
        {
            var value = values[index];
            var row = rows.Skip(index).FirstOrDefault(candidate => key(candidate.Value).Equals(key(value)));
            if (row is null)
            {
                row = new TRow();
                row.Show(value, now);
                rows.Insert(index, row);
                continue;
            }
            if (!ReferenceEquals(rows[index], row)) rows.Move(rows.IndexOf(row), index);
            row.Show(value, now);
        }
    }
}

/// <summary>A paired device: its connection, and what was last exchanged with it.</summary>
public sealed class DeviceRow : Row<DeviceSnapshot>
{
    private DeviceStatus Status => Value.Status;
    private DeviceTimes Times => Value.Times;

    public Guid Id => Value.Device.Id;
    public string Name => Value.Device.Name;
    public string StatusLabel => Status.Label();
    public Tone Tone => Status == DeviceStatus.Connected ? Tone.Good : Status.IsWarning() ? Tone.Warning : Tone.Muted;

    /// <summary>Completes <see cref="StatusLabel"/>: " since 2:05 PM", " · last seen 5 min. ago".</summary>
    public string StatusDetail
    {
        get
        {
            if (Status == DeviceStatus.Connected && Value.ConnectedSince is { } since)
            {
                // A clock time, not "5 min. ago", which would read as over.
                return " since " + (Now - since < TimeSpan.FromHours(1) ? Clock(since.LocalDateTime) : When(since));
            }
            if (Status != DeviceStatus.Offline) return "";
            return Times.LastSeenAt is { } seen ? $" \u00B7 last seen {When(seen)}" : " \u00B7 not seen yet";
        }
    }

    public string? Advice => Value.IsSyncPaused ? "Sync is paused for all devices." : Status.Advice(Name);
    public string? LastSent => Times.LastSentAt is { } sent ? $"Sent {When(sent)}" : null;
    public string? LastReceived => Times.LastReceivedAt is { } received ? $"Received {When(received)}" : null;
    public string? LastFailure =>
        Times.LastFailedAt is { } failed ? $"Last send failed {When(failed)}. {Times.LastFailure}".TrimEnd() : null;
    public bool IsUnused => Times.IsEmpty && Advice is null;
    public ObservableCollection<TransferRow> Transfers { get; } = [];

    /// <summary>Pausing one device makes no difference while all of sync is paused.</summary>
    private bool HasActions => !Value.IsSyncPaused;
    public bool CanResume => HasActions && !Value.Device.Connected;
    /// <summary>Unpairing is all that helps then, so it is offered instead of the rest.</summary>
    public bool NeedsPairing => Status == DeviceStatus.NeedsPairing;
    public bool CanPause => HasActions && Value.Device.Connected && !NeedsPairing;
    public bool CanSend => CanPause && Status is DeviceStatus.Connected or DeviceStatus.SendOnly;
    public bool ShowsCheckAgain => CanPause && !CanSend;
    public bool CanCheckAgain => Status != DeviceStatus.Checking;
    public string? Address => Value.Device.Host is { } host ? $"Address: {host}" : null;

    protected override void OnShown() => Transfers.Show(Value.Transfers, transfer => transfer.Id, Now);
    public override string ToString() => Name;
}

/// <summary>A file on its way, inside its device's card.</summary>
public sealed class TransferRow : Row<DeviceActivity>
{
    public string Id => Value.Id;
    public string Title => $"{(Value.IsSent ? "Sending" : "Receiving")} {Value.Title}";
    public double Progress => Value.Progress;
    /// <summary>The device is still being looked for, or the file read.</summary>
    public bool IsStarting => Percent == 0;
    public string ProgressText => IsStarting ? "Starting\u2026" : $"{Percent}%";
    private int Percent => (int)(Value.Progress * 100);
    public override string ToString() => Title;
}

/// <summary>One finished entry of the activity: what, to or from where, when, and what went wrong.</summary>
public sealed class ActivityRow : Row<DeviceActivity>
{
    public string Title => Value.Title;
    public string? Detail => Value.Detail;
    public string? SavedPath => Value.SavedPath;

    /// <summary>The name of a Fluent icon.</summary>
    public string Symbol => Value.Status switch
    {
        ActivityStatus.Failed => "ErrorCircle24",
        ActivityStatus.Cancelled => "Prohibited24",
        ActivityStatus.Unconfirmed => "QuestionCircle24",
        _ => Value.IsSent ? "ArrowUp24" : "ArrowDown24",
    };

    public Tone Tone => Value.Status switch
    {
        ActivityStatus.Failed => Tone.Bad,
        ActivityStatus.Unconfirmed => Tone.Warning,
        _ => Tone.Muted,
    };

    public string Summary
    {
        get
        {
            var name = Value.DeviceName;
            var text = (Value.IsSent, Value.Status) switch
            {
                (true, ActivityStatus.Failed) => $"Not sent to {name}",
                (false, ActivityStatus.Failed) => $"Not received from {name}",
                (true, ActivityStatus.Cancelled) => $"Sending to {name} was cancelled",
                (false, ActivityStatus.Cancelled) => $"Receiving from {name} was cancelled",
                (true, _) => $"Sent to {name}",
                (false, _) => $"Received from {name}",
            };
            return Value.ByteCount is { } size ? $"{text} \u00B7 {EventTime.ByteCountText(size)}" : text;
        }
    }

    public string Time
    {
        get
        {
            var text = When(Value.Time);
            return char.ToUpper(text[0], CultureInfo.CurrentCulture) + text[1..];
        }
    }

    public override string ToString() => Title;
}

/// <summary>A device nearby that can be paired with.</summary>
public sealed class PeerRow : Row<Peer>
{
    public string Name => Value.Name;
    public string Host => Value.Host;
    /// <summary>Set by the row's radio button.</summary>
    public bool IsSelected { get; set; }

    public void Select()
    {
        if (IsSelected) return;
        IsSelected = true;
        Show(Value, Now);
    }

    public override string ToString() => Name;
}

/// <summary>What the main window says about the devices.</summary>
public sealed record DevicesSummary(string Text, Tone Tone)
{
    public static DevicesSummary For(DevicesSnapshot snapshot)
    {
        if (snapshot.IsSyncPaused) return new("Sync paused", Tone.Warning);
        // Files can be dropped on the main window, so this is where their progress is looked for.
        if (snapshot.Activity.FirstOrDefault(entry => entry.IsActive) is { } entry)
        {
            var transfer = new TransferRow();
            transfer.Show(entry, snapshot.At);
            return new($"{transfer.Title} \u00B7 {transfer.ProgressText}", Tone.Good);
        }
        if (snapshot.Devices.Count == 0) return new("No devices yet", Tone.Muted);
        var connected = snapshot.Devices.Where(device => device.Status == DeviceStatus.Connected).ToArray();
        if (connected.Length > 0)
        {
            return new(connected.Length == 1
                ? $"Connected to {connected[0].Device.Name}"
                : $"{connected.Length} devices connected", Tone.Good);
        }
        return snapshot.Devices.Where(device => device.Status.IsWarning()).ToArray() is [var only]
            ? new($"{only.Device.Name}: {only.Status.Label()}", Tone.Warning)
            : new("No device connected", Tone.Muted);
    }
}
