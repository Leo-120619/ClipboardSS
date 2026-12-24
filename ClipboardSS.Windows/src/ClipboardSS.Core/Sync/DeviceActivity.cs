using System.Text.Json;
using System.Text.Json.Serialization;
using ClipboardSS.Core.Json;
using ClipboardSS.Core.Models;

namespace ClipboardSS.Core.Sync;

public enum ActivityDirection { Sent, Received }

public enum ActivityKind { Text, Image, File }

public enum ActivityStatus
{
    InProgress,
    Done,
    /// <summary>Sent, but the receiver did not confirm in time; it may still have saved the file.</summary>
    Unconfirmed,
    Failed,
    Cancelled,
}

/// <summary>
/// One clip or file sent to, or received from, one paired device. Records what happened and when, never
/// the content of a clip.
/// </summary>
public sealed record DeviceActivity(
    string Id,
    Guid DeviceId,
    string DeviceName,
    ActivityDirection Direction,
    ActivityKind Kind,
    DateTimeOffset StartedAt)
{
    public const string UnconfirmedMessage =
        "The other device did not confirm in time. Check whether the file arrived there.";

    /// <summary>Null for clips.</summary>
    public string? FileName { get; init; }
    public long? ByteCount { get; init; }
    /// <summary>Null while a file is still being sent or received.</summary>
    public DateTimeOffset? FinishedAt { get; init; }
    public ActivityStatus Status { get; init; }
    /// <summary>0 to 1.</summary>
    [JsonIgnore]
    public double Progress { get; init; }
    /// <summary>Why it did not go through, in words for the user.</summary>
    public string? Detail { get; init; }
    /// <summary>Where a received file was saved.</summary>
    public string? SavedPath { get; init; }

    [JsonIgnore]
    public bool IsActive => Status == ActivityStatus.InProgress;
    [JsonIgnore]
    public bool IsSent => Direction == ActivityDirection.Sent;
    /// <summary>When it ended, or started if it is still running.</summary>
    [JsonIgnore]
    public DateTimeOffset Time => FinishedAt ?? StartedAt;
    /// <summary>"Text", "Image" or the file's name.</summary>
    [JsonIgnore]
    public string Title => Kind switch
    {
        ActivityKind.Text => "Text",
        ActivityKind.Image => "Image",
        _ => FileName ?? "File",
    };
}

/// <summary>When one paired device was last heard from, and last sent to or received from.</summary>
public sealed record DeviceTimes
{
    public DateTimeOffset? LastSeenAt { get; init; }
    public DateTimeOffset? LastSentAt { get; init; }
    public DateTimeOffset? LastReceivedAt { get; init; }
    /// <summary>When and why the last send failed; null once a later one goes through.</summary>
    public DateTimeOffset? LastFailedAt { get; init; }
    public string? LastFailure { get; init; }

    /// <summary>Nothing was sent or received, not even in vain.</summary>
    [JsonIgnore]
    public bool IsEmpty => LastSentAt is null && LastReceivedAt is null && LastFailedAt is null;
}

/// <summary>
/// What was sent and received lately, newest first, plus the last times per device. Kept short:
/// <see cref="MaxEntries"/> entries for <see cref="Retention"/>, like clips. Not thread-safe
/// (<see cref="DeviceManager"/> guards it).
/// </summary>
public sealed class DeviceActivityLog
{
    public const int MaxEntries = 50;
    public static readonly TimeSpan Retention = TimeSpan.FromDays(7);

    private readonly List<DeviceActivity> _entries = [];
    private readonly Dictionary<Guid, DeviceTimes> _times = [];

    public IReadOnlyList<DeviceActivity> Entries => _entries.ToArray();
    public IReadOnlyList<DeviceActivity> Active => _entries.Where(entry => entry.IsActive).ToArray();
    public DeviceActivity? Find(string id) => _entries.Find(entry => entry.Id == id);
    public DeviceTimes TimesFor(Guid deviceId) => _times.GetValueOrDefault(deviceId) ?? new DeviceTimes();

    public void Add(DeviceActivity entry)
    {
        _entries.RemoveAll(existing => existing.Id == entry.Id);
        _entries.Insert(0, entry);
        if (!entry.IsActive) Record(entry);
        Prune(entry.StartedAt);
    }

    /// <summary>
    /// Changes a running entry. A finished one stays as it is, so progress that arrives late cannot reopen
    /// it. Returns whether anything changed.
    /// </summary>
    public bool Update(string id, Func<DeviceActivity, DeviceActivity> change)
    {
        var index = _entries.FindIndex(entry => entry.Id == id);
        if (index < 0 || !_entries[index].IsActive) return false;
        var next = change(_entries[index]);
        _entries[index] = next;
        if (!next.IsActive) Record(next);
        return true;
    }

    /// <summary>A received file was moved to where the user wants it.</summary>
    public void SetSavedPath(string id, string path)
    {
        var index = _entries.FindIndex(entry => entry.Id == id);
        if (index >= 0) _entries[index] = _entries[index] with { SavedPath = path };
    }

    public void NoteSeen(Guid deviceId, DateTimeOffset at) =>
        _times[deviceId] = TimesFor(deviceId) with { LastSeenAt = at };

    private void Record(DeviceActivity entry)
    {
        var times = TimesFor(entry.DeviceId);
        _times[entry.DeviceId] = (entry.Direction, entry.Status) switch
        {
            (ActivityDirection.Sent, ActivityStatus.Done or ActivityStatus.Unconfirmed) =>
                times with { LastSentAt = entry.Time, LastFailedAt = null, LastFailure = null },
            (ActivityDirection.Sent, ActivityStatus.Failed) =>
                times with { LastFailedAt = entry.Time, LastFailure = entry.Detail },
            (ActivityDirection.Received, ActivityStatus.Done) => times with { LastReceivedAt = entry.Time },
            _ => times,
        };
        // It answered, so it was there: "last seen" must not be older than what was exchanged.
        if (entry.Status == ActivityStatus.Done && !(times.LastSeenAt > entry.Time)) NoteSeen(entry.DeviceId, entry.Time);
    }

    /// <summary>Drops entries that are too old or too many; running ones always stay.</summary>
    public void Prune(DateTimeOffset now)
    {
        _entries.RemoveAll(entry => !entry.IsActive && entry.Time < now - Retention);
        for (var index = _entries.Count - 1; index >= 0 && _entries.Count > MaxEntries; index--)
            if (!_entries[index].IsActive) _entries.RemoveAt(index);
    }

    public void ClearFinished() => _entries.RemoveAll(entry => !entry.IsActive);

    /// <summary>Forgets everything about devices that are no longer paired.</summary>
    public void Retain(IReadOnlySet<Guid> pairedIds)
    {
        _entries.RemoveAll(entry => !pairedIds.Contains(entry.DeviceId));
        foreach (var id in _times.Keys.Where(id => !pairedIds.Contains(id)).ToArray()) _times.Remove(id);
    }

    public string ToJson() => JsonSerializer.Serialize(
        new
        {
            Entries = _entries.Where(entry => !entry.IsActive),
            Devices = _times.ToDictionary(pair => pair.Key.ToString("D"), pair => pair.Value),
        },
        WireJson.Options);

    /// <summary>Restores a saved log. Anything unreadable is skipped: it is only history.</summary>
    public void Restore(string json, DateTimeOffset now)
    {
        _entries.Clear();
        _times.Clear();
        try
        {
            using var document = JsonDocument.Parse(json);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return;
            if (root.TryGetProperty("entries", out var entries) && entries.ValueKind == JsonValueKind.Array)
                foreach (var item in entries.EnumerateArray())
                    if (Read<DeviceActivity>(item) is { IsActive: false, Id: not null } entry)
                        _entries.Add(entry with { DeviceName = SafeName.Device(entry.DeviceName ?? ""), Progress = 1 });
            if (root.TryGetProperty("devices", out var devices) && devices.ValueKind == JsonValueKind.Object)
                foreach (var item in devices.EnumerateObject())
                    if (Guid.TryParse(item.Name, out var id) && Read<DeviceTimes>(item.Value) is { } times)
                        _times[id] = times;
        }
        catch (JsonException)
        {
            // Not JSON at all.
        }
        Prune(now);
    }

    private static T? Read<T>(JsonElement element) where T : class
    {
        try { return element.Deserialize<T>(WireJson.Options); }
        catch (JsonException) { return null; }
    }
}
