namespace ClipboardSS.Core.Sync;

/// <summary>How one clip send to one device ended.</summary>
public enum ClipDeliveryOutcome
{
    Delivered,
    /// <summary>401: the other device has this one paused, or no longer paired.</summary>
    Refused,
    NeedsUpdate,
    ClockOutOfSync,
    /// <summary>It answered, but could not take the clip: unreadable, or an error there.</summary>
    Rejected,
    /// <summary>More than a request may hold, so it was not even sent.</summary>
    TooLarge,
    Unreachable,
}

/// <summary>What the Devices window says about one paired device.</summary>
public enum DeviceStatus
{
    Paused,
    NeedsUpdate,
    ClockOutOfSync,
    /// <summary>We reach it and it reaches us.</summary>
    Connected,
    /// <summary>We reach it, but it has not checked in with us.</summary>
    SendOnly,
    /// <summary>It reaches us, but we cannot reach it.</summary>
    ReceiveOnly,
    Checking,
    /// <summary>It answers, but was unpaired there.</summary>
    NeedsPairing,
    Offline,
}

public static class DeviceStatuses
{
    /// <param name="reachable">It answers our pings.</param>
    /// <param name="heard">It contacted us within <see cref="DeviceLinkTracker.InboundFreshness"/>.</param>
    /// <param name="checking">There is no final answer yet.</param>
    /// <param name="notPaired">It refused our last ping. Anyone could say so, so it only explains an offline device.</param>
    public static DeviceStatus Resolve(
        bool paused, bool needsUpdate, bool clockOutOfSync, bool reachable, bool heard, bool checking, bool notPaired)
    {
        if (paused) return DeviceStatus.Paused;
        if (needsUpdate) return DeviceStatus.NeedsUpdate;
        if (clockOutOfSync) return DeviceStatus.ClockOutOfSync;
        if (reachable && heard) return DeviceStatus.Connected;
        if (checking) return DeviceStatus.Checking;
        if (reachable) return DeviceStatus.SendOnly;
        if (heard) return DeviceStatus.ReceiveOnly;
        return notPaired ? DeviceStatus.NeedsPairing : DeviceStatus.Offline;
    }

    public static string Label(this DeviceStatus status) => status switch
    {
        DeviceStatus.Paused => "Paused",
        DeviceStatus.NeedsUpdate => "Needs update",
        DeviceStatus.ClockOutOfSync => "Clock out of sync",
        DeviceStatus.Connected => "Connected",
        DeviceStatus.SendOnly => "Send only",
        DeviceStatus.ReceiveOnly => "Receive only",
        DeviceStatus.Checking => "Checking\u2026",
        DeviceStatus.NeedsPairing => "Needs pairing",
        _ => "Offline",
    };

    /// <summary>Whether the user can do something about it.</summary>
    public static bool IsWarning(this DeviceStatus status) => status is
        DeviceStatus.NeedsUpdate or DeviceStatus.ClockOutOfSync or DeviceStatus.NeedsPairing
        or DeviceStatus.SendOnly or DeviceStatus.ReceiveOnly;

    /// <summary>What it means and what to do; null when the label says it all.</summary>
    public static string? Advice(this DeviceStatus status, string name) => status switch
    {
        DeviceStatus.Paused => "Nothing is sent or received until you resume.",
        DeviceStatus.NeedsUpdate => $"Update ClipboardSS on {name} to sync with it.",
        DeviceStatus.ClockOutOfSync => "Set the date and time to automatic on both devices.",
        DeviceStatus.SendOnly =>
            $"You can send to {name}, but it has not checked in here. Open ClipboardSS on {name}.",
        DeviceStatus.ReceiveOnly =>
            $"{name} can send here, but this device cannot reach it. Check for a firewall or VPN on {name}.",
        DeviceStatus.NeedsPairing => $"{name} is no longer paired with this device. Unpair it here, then pair them again.",
        _ => null,
    };

    /// <summary>Why a clip did not arrive; null when it did.</summary>
    public static string? FailureMessage(this ClipDeliveryOutcome outcome) => outcome switch
    {
        ClipDeliveryOutcome.Refused => "Sync is paused there, or it is no longer paired with this device.",
        ClipDeliveryOutcome.NeedsUpdate => "ClipboardSS needs an update there.",
        ClipDeliveryOutcome.ClockOutOfSync => "The clocks are out of sync.",
        ClipDeliveryOutcome.Rejected => "It could not be saved there.",
        ClipDeliveryOutcome.TooLarge => "The clip is too large. Send it as a file instead.",
        ClipDeliveryOutcome.Unreachable => "It could not be reached.",
        _ => null,
    };
}

/// <summary>
/// Follows both directions of the link to each paired device: which ones answer our pings, which ones
/// contact us, and since when both work. In-memory only; not thread-safe (<see cref="DeviceManager"/> guards it).
/// </summary>
public sealed class DeviceLinkTracker
{
    /// <summary>A device counts as reaching us while its last authenticated request is this recent (three missed 5 s pings).</summary>
    public static readonly TimeSpan InboundFreshness = TimeSpan.FromSeconds(15);
    /// <summary>How long the address a device last contacted us from is worth pinging.</summary>
    public static readonly TimeSpan InboundHostLifetime = TimeSpan.FromSeconds(60);
    /// <summary>
    /// Checks in a row a device must miss before it stops counting as reachable: one lost packet must
    /// not make it look offline.
    /// </summary>
    public const int MissesBeforeUnreachable = 2;

    /// <param name="Check">The check this comes from.</param>
    /// <param name="MissingSince">When the first of these misses was noted.</param>
    private readonly record struct Outbound(
        int Check,
        DateTimeOffset? ReachableSince,
        int Misses = 0,
        DateTimeOffset? MissingSince = null);

    private readonly Dictionary<Guid, DateTimeOffset> _lastContact = [];
    private readonly Dictionary<Guid, (string Host, DateTimeOffset At)> _lastHost = [];
    private readonly Dictionary<Guid, Outbound> _outbound = [];
    private readonly Dictionary<Guid, DateTimeOffset> _connectedSince = [];
    private HashSet<Guid> _heard = [];
    private int _checks;

    /// <summary>
    /// The address a request came from, in a form worth pinging back: IPv4-mapped IPv6 is unwrapped, and
    /// link-local IPv6 (useless without its interface scope) and loopback are dropped.
    /// </summary>
    public static string? NominableHost(string remoteHost)
    {
        var host = remoteHost.Trim();
        if (host.StartsWith("::ffff:", StringComparison.OrdinalIgnoreCase)) host = host[7..];
        return host.Length == 0
            || host.StartsWith("fe80", StringComparison.OrdinalIgnoreCase)
            || host == "::1"
            || host.StartsWith("127.", StringComparison.Ordinal)
                ? null
                : host;
    }

    /// <summary>
    /// Records an authenticated request (an answered ping, or an accepted clip or file). A source address
    /// that is no use to us keeps the last useful one.
    /// </summary>
    public void NoteContact(Guid deviceId, string remoteHost, DateTimeOffset now)
    {
        _lastContact[deviceId] = now;
        if (NominableHost(remoteHost) is { } host) _lastHost[deviceId] = (host, now);
    }

    /// <summary>
    /// Addresses devices contacted us from within <see cref="InboundHostLifetime"/>. They only nominate a
    /// host to ping; a pong still has to prove it.
    /// </summary>
    public IReadOnlyDictionary<Guid, string> RecentHosts(DateTimeOffset now) => _lastHost
        .Where(entry => now - entry.Value.At <= InboundHostLifetime)
        .ToDictionary(entry => entry.Key, entry => entry.Value.Host);

    /// <summary>Numbers a check that is about to start, for <see cref="NoteCheck"/>.</summary>
    public int BeginCheck() => ++_checks;

    /// <summary>
    /// Records whether a device answered the check numbered <paramref name="check"/>. A miss older than what
    /// is already known is ignored: checks overlap, and a slow one must not undo a newer one. An answer always
    /// counts, since a slow check looks in more places. With <paramref name="definite"/>, one miss is enough.
    /// </summary>
    public void NoteCheck(Guid deviceId, int check, bool answered, DateTimeOffset now, bool definite = false)
    {
        var known = _outbound.TryGetValue(deviceId, out var last) ? last : (Outbound?)null;
        if (answered)
        {
            _outbound[deviceId] = new(Math.Max(check, known?.Check ?? 0), known?.ReachableSince ?? now);
            return;
        }
        if (known?.Check > check) return;
        var misses = (known?.Misses ?? 0) + 1;
        var stillReachable = !definite && misses < MissesBeforeUnreachable;
        _outbound[deviceId] = new(check, stillReachable ? known?.ReachableSince : null, misses, known?.MissingSince ?? now);
    }

    public bool IsReachable(Guid deviceId) =>
        _outbound.TryGetValue(deviceId, out var outbound) && outbound.ReachableSince is not null;

    public IReadOnlySet<Guid> ReachableIds =>
        _outbound.Where(entry => entry.Value.ReachableSince is not null).Select(entry => entry.Key).ToHashSet();

    /// <summary>Whether a device reaches us.</summary>
    public bool IsHeard(Guid deviceId) => _heard.Contains(deviceId);

    /// <summary>
    /// While a device is unreachable, only a contact made since it stopped answering says that it still reaches
    /// us. One that left the network checked in just before that.
    /// </summary>
    private bool IsHeardAt(Guid deviceId, DateTimeOffset lastContact, DateTimeOffset now) =>
        now - lastContact <= InboundFreshness
        && !(_outbound.TryGetValue(deviceId, out var outbound)
            && outbound is { ReachableSince: null, MissingSince: { } missingSince }
            && lastContact <= missingSince);

    /// <summary>
    /// Whether it is too early to call the link one-way or down: the first check has not ended, or the
    /// device answered it only just now and has had no time to check in itself.
    /// </summary>
    public bool IsSettling(Guid deviceId, DateTimeOffset now) =>
        !_outbound.TryGetValue(deviceId, out var outbound)
        || (outbound.ReachableSince is { } since && now - since < InboundFreshness);

    /// <summary>When both directions last started working; null while they do not.</summary>
    public DateTimeOffset? ConnectedSince(Guid deviceId) =>
        _connectedSince.TryGetValue(deviceId, out var since) ? since : null;

    /// <summary>Brings the time-based state up to <paramref name="now"/>. Returns whether it changed.</summary>
    public bool Refresh(DateTimeOffset now)
    {
        var heard = _lastContact
            .Where(entry => IsHeardAt(entry.Key, entry.Value, now))
            .Select(entry => entry.Key)
            .ToHashSet();
        var both = heard.Intersect(ReachableIds).ToHashSet();
        var changed = !heard.SetEquals(_heard) || !both.SetEquals(_connectedSince.Keys);
        _heard = heard;
        foreach (var id in _connectedSince.Keys.Except(both).ToArray()) _connectedSince.Remove(id);
        foreach (var id in both) _connectedSince.TryAdd(id, now);
        return changed;
    }

    /// <summary>Forgets what is known about the way to a device, so that it is checked afresh.</summary>
    public void ForgetCheck(Guid deviceId)
    {
        _outbound.Remove(deviceId);
        _connectedSince.Remove(deviceId);
    }

    /// <summary>Forgets every link, for when checks stop (sync paused).</summary>
    public void Reset()
    {
        _outbound.Clear();
        _connectedSince.Clear();
        _lastContact.Clear();
        _heard = [];
    }

    /// <summary>Forgets devices that are no longer paired.</summary>
    public void Retain(IReadOnlySet<Guid> pairedIds)
    {
        Keep(_lastContact, pairedIds);
        Keep(_lastHost, pairedIds);
        Keep(_outbound, pairedIds);
        Keep(_connectedSince, pairedIds);
        _heard.IntersectWith(pairedIds);
    }

    private static void Keep<T>(Dictionary<Guid, T> values, IReadOnlySet<Guid> ids)
    {
        foreach (var id in values.Keys.Where(id => !ids.Contains(id)).ToArray()) values.Remove(id);
    }
}
