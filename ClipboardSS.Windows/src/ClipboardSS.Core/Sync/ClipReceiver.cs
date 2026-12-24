using ClipboardSS.Core.Models;
using ClipboardSS.Core.Storage;

namespace ClipboardSS.Core.Sync;

public enum ReceiveStatus
{
    Added,
    Duplicate,
}

public sealed record ReceiveResult(ReceiveStatus Status, ClipItem? Clip = null);

public sealed class ClipReceiver(
    ClipStore store,
    IPasteboardClient pasteboard,
    IImageValidator? imageValidator = null)
{
    private readonly IImageValidator _imageValidator = imageValidator ?? new MagicNumberImageValidator();

    public ReceiveResult Receive(ClipPayload payload)
    {
        var known = store.Items.Select(item => item.Id).ToHashSet();
        ClipItem clip;
        switch (payload.Type)
        {
            case ClipType.Text:
                if (payload.Text is null)
                {
                    throw new InvalidDataException("Missing text payload.");
                }

                clip = store.AddText(payload.Text);
                pasteboard.ClearContents();
                pasteboard.WriteText(payload.Text);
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
                pasteboard.ClearContents();
                pasteboard.WriteImageData(imageData);
                break;
            default:
                throw new InvalidDataException("Unknown clip type.");
        }

        return known.Contains(clip.Id)
            ? new ReceiveResult(ReceiveStatus.Duplicate)
            : new ReceiveResult(ReceiveStatus.Added, clip);
    }
}
