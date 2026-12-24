using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace ClipboardSS.App.Tests;

internal static class SamplePicture
{
    /// <summary>A PNG of one pixel.</summary>
    public static byte[] Png() => Encode(new PngBitmapEncoder());

    /// <summary>A JPEG of one pixel.</summary>
    public static byte[] Jpeg() => Encode(new JpegBitmapEncoder());

    private static byte[] Encode(BitmapEncoder encoder)
    {
        encoder.Frames.Add(BitmapFrame.Create(BitmapSource.Create(1, 1, 96, 96, PixelFormats.Bgra32, null, new byte[4], 4)));
        using var stream = new MemoryStream();
        encoder.Save(stream);
        return stream.ToArray();
    }
}
