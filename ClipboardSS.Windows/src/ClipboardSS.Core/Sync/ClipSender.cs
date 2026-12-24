using System.Text.Json;
using ClipboardSS.Core.Crypto;
using ClipboardSS.Core.Json;
using ClipboardSS.Core.Models;
using ClipboardSS.Core.Protocol;
using ClipboardSS.Core.Storage;

namespace ClipboardSS.Core.Sync;

/// <summary>How one clip send to one paired device ended.</summary>
/// <param name="Reason">Why it was not delivered, for the log; never clip content.</param>
public sealed record ClipDelivery(Guid DeviceId, string DeviceName, ClipDeliveryOutcome Outcome, string? Reason = null)
{
    /// <summary>What to tell the user: "Sent to A and B. Not sent to C. It could not be reached."</summary>
    public static string Message(IEnumerable<ClipDelivery> deliveries) => string.Join(" ", deliveries
        .GroupBy(delivery => delivery.Outcome)
        .OrderBy(group => group.Key)
        .Select(group => (Names: JoinNames(group.Select(delivery => delivery.DeviceName).ToArray()), Failure: group.Key.FailureMessage()))
        .Select(group => group.Failure is null ? $"Sent to {group.Names}." : $"Not sent to {group.Names}. {group.Failure}"));

    /// <summary>"A", "A and B", "A, B and C".</summary>
    private static string JoinNames(string[] names) =>
        names.Length == 1 ? names[0] : $"{string.Join(", ", names[..^1])} and {names[^1]}";
}

public sealed class ClipSender(
    DeviceIdentity identity,
    PairedDeviceStore pairedStore,
    IPeerTransport transport,
    string storageDirectory)
{
    /// <summary>Sends <paramref name="clip"/> to every paired device among <paramref name="peers"/> at once.</summary>
    /// <param name="onDelivery">
    /// Gets each result as soon as it is known, one at a time. A device that is asleep takes until the timeout, and
    /// the results of the others must not wait for that.
    /// </param>
    public async Task<IReadOnlyList<ClipDelivery>> BroadcastAsync(
        ClipItem clip,
        IEnumerable<Peer> peers,
        CancellationToken cancellationToken = default,
        Action<ClipDelivery>? onDelivery = null)
    {
        var targets = peers
            .Where(peer => peer.Id != identity.Id)
            .Select(peer => (Peer: peer, Key: PairKey(peer.Id)))
            .Where(target => target.Key is not null)
            .Select(target => (target.Peer, Key: target.Key!))
            .ToArray();
        if (targets.Length == 0) return [];

        string? imageBase64 = null;
        string? imageExtension = null;
        // Peers on an older wire protocol are listed but never sent to.
        if (clip.Type == ClipType.Image && clip.ImagePath is not null && targets.Any(target => !target.Peer.NeedsUpdate))
        {
            var path = Path.Combine(storageDirectory, clip.ImagePath);
            imageBase64 = Convert.ToBase64String(await File.ReadAllBytesAsync(path, cancellationToken));
            imageExtension = Path.GetExtension(path).TrimStart('.');
        }

        var payload = new ClipPayload
        {
            Id = clip.Id,
            Type = clip.Type,
            CreatedAt = clip.CreatedAt,
            Text = clip.Text,
            ImageBase64 = imageBase64,
            ImageExtension = imageExtension,
            PreviewText = clip.PreviewText,
            ContentHash = clip.ContentHash,
            SourceDeviceName = identity.Name,
        };
        var sends = targets.Select(target => SendAsync(payload, target.Peer, target.Key, cancellationToken)).ToArray();
        var pending = sends.ToList();
        while (pending.Count > 0)
        {
            var ended = await Task.WhenAny(pending);
            pending.Remove(ended);
            onDelivery?.Invoke(await ended);
        }
        return await Task.WhenAll(sends);
    }

    /// <summary>Null if there is none. One that cannot be read must not keep the clip from the other devices.</summary>
    private byte[]? PairKey(Guid deviceId)
    {
        try { return pairedStore.GetKey(deviceId); }
        catch (Exception) { return null; }
    }

    private async Task<ClipDelivery> SendAsync(ClipPayload payload, Peer peer, byte[] key, CancellationToken cancellationToken)
    {
        ClipDelivery Ended(ClipDeliveryOutcome outcome, string? reason = null) => new(peer.Id, peer.Name, outcome, reason);
        if (peer.NeedsUpdate) return Ended(ClipDeliveryOutcome.NeedsUpdate, "older protocol version");
        try
        {
            var envelope = EnvelopeCrypto.Seal(payload, EnvelopePurpose.Clip, identity.Id, peer.Id, key);
            var body = JsonSerializer.SerializeToUtf8Bytes(envelope, WireJson.Options);
            if (body.Length > HttpCodec.MaxBodySize) return Ended(ClipDeliveryOutcome.TooLarge, $"{body.Length} bytes");
            var request = new HttpRequest(
                "POST",
                "/v1/clip",
                new Dictionary<string, string> { ["Content-Type"] = "application/json" },
                body);
            var response = HttpCodec.ParseResponse(await transport.SendAsync(
                HttpCodec.EncodeRequest(request, $"{peer.Host}:{peer.Port}"),
                peer,
                cancellationToken: cancellationToken));
            var reason = $"HTTP {response.StatusCode}";
            return response.StatusCode switch
            {
                200 => Ended(ClipDeliveryOutcome.Delivered),
                426 => Ended(ClipDeliveryOutcome.NeedsUpdate, reason),
                401 => Ended(ClipDeliveryOutcome.Refused, reason),
                _ when WireProtocol.IsStaleResponse(response.StatusCode, response.Body) =>
                    Ended(ClipDeliveryOutcome.ClockOutOfSync, reason),
                _ => Ended(ClipDeliveryOutcome.Rejected, reason),
            };
        }
        catch (Exception exception) when (!cancellationToken.IsCancellationRequested)
        {
            return Ended(ClipDeliveryOutcome.Unreachable, exception.Message);
        }
    }
}
