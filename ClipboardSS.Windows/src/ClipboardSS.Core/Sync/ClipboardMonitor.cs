using ClipboardSS.Core.Crypto;
using ClipboardSS.Core.Models;
using ClipboardSS.Core.Storage;

namespace ClipboardSS.Core.Sync;

/// <summary>Notices what is copied in other apps. Not thread-safe.</summary>
public sealed class ClipboardMonitor(IPasteboardClient pasteboard, ClipStore store, Func<DateTimeOffset>? now = null)
{
    /// <summary>
    /// The same content again within this time is no new copy: many apps put it on the clipboard twice, and some
    /// tools put back what they find there.
    /// </summary>
    private static readonly TimeSpan SameCopy = TimeSpan.FromSeconds(2);

    private readonly Func<DateTimeOffset> _now = now ?? (() => DateTimeOffset.UtcNow);
    private long? _lastChangeCount;
    private (string ContentHash, DateTimeOffset At)? _last;

    /// <summary>
    /// Treats what is on the clipboard as already seen, so that the next <see cref="Poll"/> does not take it for a
    /// copy. Used when the app itself wrote to the clipboard (a received clip, a copy from the history).
    /// </summary>
    /// <param name="contentHash">The hash of what the app wrote.</param>
    public void IgnoreCurrentChange(string? contentHash = null)
    {
        _lastChangeCount = pasteboard.CurrentChangeCount();
        _last = contentHash is null ? null : (contentHash, _now());
    }

    /// <summary>
    /// Stores a new copy and returns its clip. Null when the clipboard has not changed, the change was the app's own
    /// write or no new copy, or there is nothing on it to take. Only the returned clip should be sent.
    /// </summary>
    public ClipItem? Poll()
    {
        var changeCount = pasteboard.CurrentChangeCount();
        if (changeCount == _lastChangeCount) return null;

        var snapshot = pasteboard.ReadSnapshot();
        _lastChangeCount = changeCount;
        var image = snapshot.ImageData is { Length: > 0 } data ? data : null;
        if (image is null && string.IsNullOrEmpty(snapshot.Text))
        {
            _last = null;
            return null;
        }

        var contentHash = image is null ? ContentHasher.TextHash(snapshot.Text!) : ContentHasher.ImageHash(image);
        var isSameCopy = _last is { } last && last.ContentHash == contentHash && (_now() - last.At).Duration() < SameCopy;
        _last = (contentHash, _now());
        if (isSameCopy) return null;
        return image is null ? store.AddText(snapshot.Text!) : store.AddImageData(image, "png");
    }
}
