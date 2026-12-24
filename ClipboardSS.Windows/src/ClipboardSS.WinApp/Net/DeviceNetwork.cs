using ClipboardSS.Core.Models;
using ClipboardSS.Core.Sync;

namespace ClipboardSS.App.Net;

/// <summary>The real local network, as <see cref="DeviceManager"/> sees it.</summary>
public sealed class DeviceNetwork(MdnsService mdns, SubnetSweeper sweeper, Guid localDeviceId) : IDeviceNetwork
{
    public IReadOnlyList<Peer> VisiblePeers => mdns.Peers;

    public Task<PingOutcome> PingAsync(string host, Guid deviceId, byte[] pairKey, CancellationToken cancellationToken) =>
        sweeper.PingHostAsync(host, deviceId, localDeviceId, pairKey, cancellationToken);

    public Task<IReadOnlyList<Peer>> SweepAsync(CancellationToken cancellationToken) => sweeper.SweepAsync(cancellationToken);
}
