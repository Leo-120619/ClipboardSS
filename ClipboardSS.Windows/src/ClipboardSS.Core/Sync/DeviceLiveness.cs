using ClipboardSS.Core.Models;

namespace ClipboardSS.Core.Sync;

/// <summary>Outcome of pinging paired devices: who answered a valid pong, and where.</summary>
public sealed class LivenessReport
{
    /// <summary>Devices that answered a valid pong, keyed to the host that answered.</summary>
    public Dictionary<Guid, string> VerifiedHosts { get; } = [];
    /// <summary>Devices that answered 426 and no valid pong.</summary>
    public HashSet<Guid> UpgradeRequired { get; } = [];
    /// <summary>Devices that answered <c>400 stale</c> (clock out of sync) and no valid pong.</summary>
    public HashSet<Guid> ClockSkew { get; } = [];
    /// <summary>Devices that answered that they have no pairing with us, and no valid pong.</summary>
    public HashSet<Guid> NotPaired { get; } = [];

    public IReadOnlySet<Guid> OnlineIds => VerifiedHosts.Keys.ToHashSet();

    public void Merge(LivenessReport other)
    {
        foreach (var (id, host) in other.VerifiedHosts) VerifiedHosts.TryAdd(id, host);
        UpgradeRequired.UnionWith(other.UpgradeRequired);
        UpgradeRequired.ExceptWith(VerifiedHosts.Keys);
        ClockSkew.UnionWith(other.ClockSkew);
        ClockSkew.ExceptWith(VerifiedHosts.Keys);
        NotPaired.UnionWith(other.NotPaired);
        NotPaired.ExceptWith(VerifiedHosts.Keys);
    }
}

/// <summary>
/// Liveness decisions. mDNS and the stored address only nominate hosts; a paired device is online,
/// and its stored host moves, only at a host that answered a valid pong (see <see cref="LivenessPing"/>).
/// Independent of <see cref="PairedDevice.Connected"/>, which is a local pause switch.
/// </summary>
public static class DeviceLiveness
{
    /// <summary>
    /// Hosts to ping for a device: the address it contacted us from lately (<paramref name="recentHost"/>),
    /// its current mDNS address(es), then the stored one.
    /// </summary>
    public static IReadOnlyList<string> CandidateHosts(
        PairedDevice device, IEnumerable<Peer> mdnsPeers, string? recentHost = null) =>
        mdnsPeers
            .Where(peer => peer.Id == device.Id)
            .Select(peer => peer.Host)
            .Prepend(recentHost)
            .Append(device.Host)
            .OfType<string>()
            .Where(host => !string.IsNullOrWhiteSpace(host))
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .ToArray();

    /// <summary>Pings <paramref name="hosts"/> in order and stops at the first valid pong.</summary>
    public static async Task<LivenessReport> VerifyAsync(
        PairedDevice device,
        IEnumerable<string> hosts,
        Func<PairedDevice, string, CancellationToken, Task<PingOutcome>> ping,
        CancellationToken cancellationToken = default)
    {
        var report = new LivenessReport();
        foreach (var host in hosts)
        {
            switch (await ping(device, host, cancellationToken))
            {
                case PingOutcome.Alive:
                    // Whatever another host said in its name does not matter then.
                    report = new LivenessReport();
                    report.VerifiedHosts[device.Id] = host;
                    return report;
                case PingOutcome.UpgradeRequired:
                    report.UpgradeRequired.Add(device.Id);
                    break;
                case PingOutcome.ClockSkew:
                    report.ClockSkew.Add(device.Id);
                    break;
                case PingOutcome.NotPaired:
                    report.NotPaired.Add(device.Id);
                    break;
            }
        }
        return report;
    }

    /// <summary>Pings every paired device concurrently, at its <see cref="CandidateHosts"/> in order.</summary>
    public static async Task<LivenessReport> ResolveAsync(
        IEnumerable<PairedDevice> devices,
        IEnumerable<Peer> mdnsPeers,
        Func<PairedDevice, string, CancellationToken, Task<PingOutcome>> ping,
        CancellationToken cancellationToken = default,
        IReadOnlyDictionary<Guid, string>? recentHosts = null)
    {
        var peers = mdnsPeers.ToArray();
        var partials = await Task.WhenAll(devices.Select(device => VerifyAsync(
            device, CandidateHosts(device, peers, recentHosts?.GetValueOrDefault(device.Id)), ping, cancellationToken)));
        var report = new LivenessReport();
        foreach (var partial in partials) report.Merge(partial);
        return report;
    }

    /// <summary>Stored-host changes a report calls for: devices whose pong came from a host other than the stored one.</summary>
    public static IReadOnlyDictionary<Guid, string> HostUpdates(IEnumerable<PairedDevice> devices, LivenessReport report)
    {
        var updates = new Dictionary<Guid, string>();
        foreach (var device in devices)
            if (report.VerifiedHosts.TryGetValue(device.Id, out var host) && host != device.Host)
                updates[device.Id] = host;
        return updates;
    }

    /// <summary>
    /// Whether a device speaks an older wire protocol. An unauthenticated mDNS <c>v &lt; 2</c> counts only
    /// while the device has not proved v2 with a valid pong (<paramref name="verifiedIds"/>), so a LAN
    /// impostor cannot block a live device.
    /// </summary>
    public static bool NeedsUpdate(
        Guid deviceId, IEnumerable<Peer> mdnsPeers, IReadOnlySet<Guid> outdatedIds, IReadOnlySet<Guid> verifiedIds) =>
        outdatedIds.Contains(deviceId)
        || (!verifiedIds.Contains(deviceId) && mdnsPeers.Any(peer => peer.Id == deviceId && peer.NeedsUpdate));

    /// <summary>
    /// Where to send a clip: every device that is not paused, at its stored host (the last one that answered
    /// a valid pong), never at an address only mDNS claims.
    /// </summary>
    public static IReadOnlyList<Peer> SendTargets(
        IEnumerable<PairedDevice> devices,
        IReadOnlyCollection<Peer> mdnsPeers,
        IReadOnlySet<Guid> outdatedIds,
        IReadOnlySet<Guid> verifiedIds) =>
        devices
            .Where(device => device.Connected && !string.IsNullOrWhiteSpace(device.Host))
            .Select(device => new Peer(device.Id, device.Name, device.Host!, 51888,
                NeedsUpdate(device.Id, mdnsPeers, outdatedIds, verifiedIds) ? WireProtocol.Version - 1 : WireProtocol.Version))
            .ToArray();

    /// <summary>
    /// Applies <paramref name="updates"/> through <paramref name="updateHost"/>. A storage error on one
    /// device never stops the others or escapes (the liveness timer calls this); the last error's message
    /// is returned, or null when every update was stored.
    /// </summary>
    public static string? StoreHostUpdates(IReadOnlyDictionary<Guid, string> updates, Action<Guid, string> updateHost)
    {
        string? error = null;
        foreach (var (id, host) in updates)
        {
            try { updateHost(id, host); }
            catch (Exception exception) { error = exception.Message; }
        }
        return error;
    }
}
