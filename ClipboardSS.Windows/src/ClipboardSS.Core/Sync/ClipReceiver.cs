using ClipboardSS.Core.Models;
using ClipboardSS.Core.Storage;

namespace ClipboardSS.Core.Sync;

public enum ReceiveStatus
{
    Added,
    Duplicate,
}

public sealed record ReceiveResult(ReceiveStatus Status, ClipItem? Clip = null);

/// <summary>
/// Which clip each device sent last. Every copy travels on its own, so a large picture can arrive after the text that
/// was copied next. It is still a clip to list, but must not replace that text on the clipboard.
/// </summary>
internal sealed class ClipOrder
{
    /// <summary>No request takes longer to arrive. A clip that seems older than this was not overtaken: the clock of
    /// its device was set back.</summary>
    private static readonly TimeSpan LongestDelay = TimeSpan.FromSeconds(15);

    private readonly Dictionary<Guid, DateTimeOffset> _newest = [];

    /// <summary>Whether nothing the device sent later has arrived before this clip.</summary>
    public bool IsNewest(Guid deviceId, DateTimeOffset sentAt)
    {
        var delay = _newest.TryGetValue(deviceId, out var newest) ? newest - sentAt : TimeSpan.Zero;
        if (delay > TimeSpan.Zero && delay <= LongestDelay) return false;
        _newest[deviceId] = sentAt;
        return true;
    }
}

/// <summary>Stores what paired devices send and puts it on the clipboard. Not thread-safe.</summary>
/// <param name="monitor">
/// Told to skip the change each clip makes to the clipboard, so that it is not taken for a copy and sent back.
/// </param>
public sealed class ClipReceiver(
    ClipStore store,
    IPasteboardClient pasteboard,
    ClipboardMonitor? monitor = null,
    IImageValidator? imageValidator = null)
{
    private readonly IImageValidator _imageValidator = imageValidator ?? new MagicNumberImageValidator();
    private readonly ClipOrder _order = new();

    public ReceiveResult Receive(ClipPayload payload, Guid sourceDeviceId, DateTimeOffset sentAt)
    {
        var known = store.Items.Select(item => item.Id).ToHashSet();
        ClipItem clip;
        Action write;
        switch (payload.Type)
        {
            case ClipType.Text:
                if (payload.Text is null)
                {
                    throw new InvalidDataException("Missing text payload.");
                }

                clip = store.AddText(payload.Text);
                write = () => pasteboard.WriteText(payload.Text);
                break;
            case ClipType.Image:
                if (payload.ImageBase64 is null)
                {
                    throw new InvalidDataException("Missing image payload.");
                }

                byte[] imageData;
                try
                {
                    imageData = Convert.FromBase64String(payload.ImageBase64);
                }
                catch (FormatException exception)
                {
                    throw new InvalidDataException("Invalid image payload.", exception);
                }

                if (!_imageValidator.IsValidImage(imageData))
                {
                    throw new InvalidDataException("Image payload is not a decodable image.");
                }

                clip = store.AddImageData(
                    imageData,
                    payload.ImageExtension ?? "png",
                    payload.PreviewText);
                write = () => pasteboard.WriteImageData(imageData);
                break;
            default:
                throw new InvalidDataException("Unknown clip type.");
        }

        if (_order.IsNewest(sourceDeviceId, sentAt))
        {
            pasteboard.ClearContents();
            write();
            monitor?.IgnoreCurrentChange(clip.ContentHash);
        }

        return known.Contains(clip.Id)
            ? new ReceiveResult(ReceiveStatus.Duplicate)
            : new ReceiveResult(ReceiveStatus.Added, clip);
    }
}
