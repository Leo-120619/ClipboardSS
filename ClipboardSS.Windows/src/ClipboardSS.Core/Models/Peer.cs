namespace ClipboardSS.Core.Models;

/// <param name="ProtocolVersion">
/// Wire protocol version the peer advertised (mDNS TXT <c>v</c> or <c>/v1/id</c> <c>v</c>).
/// Peers resolved without an advertisement (stored host) are assumed current.
/// </param>
public sealed record Peer(Guid Id, string Name, string Host, ushort Port, int ProtocolVersion = WireProtocol.Version)
{
    private readonly string _name = SafeName.Device(Name);
    /// <summary>The name the other device advertises, cleaned for display.</summary>
    public string Name { get => _name; init => _name = SafeName.Device(value); }

    /// <summary>The peer speaks an older wire protocol: list it, but never send to it.</summary>
    public bool NeedsUpdate => ProtocolVersion < WireProtocol.Version;
}
