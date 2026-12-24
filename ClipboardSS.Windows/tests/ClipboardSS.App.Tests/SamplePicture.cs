using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace ClipboardSS.App.Tests;

internal static class SamplePicture
{
    /// <summary>A PNG of one pixel.</summary>
    public static byte[] Png()
    {
        var pixel = BitmapSource.Create(1, 1, 96, 96, PixelFormats.Bgra32, null, new byte[4], 4);
        var encoder = new PngBitmapEncoder { Frames = { BitmapFrame.Create(pixel) } };
        using var stream = new MemoryStream();
        encoder.Save(stream);
        return stream.ToArray();
    }
}
