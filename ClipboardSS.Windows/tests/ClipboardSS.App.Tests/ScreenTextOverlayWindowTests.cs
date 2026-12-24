using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using ClipboardSS.App.Capture;
using ClipboardSS.Core.Selection;

namespace ClipboardSS.App.Tests;

public sealed class ScreenTextOverlayWindowTests
{
    [Fact]
    public Task DragCanStartBesideTheText() => UiThread.RunAsync(async () =>
    {
        var snapshot = new ScreenSnapshot(0, new PhysicalRect(-10_000, 0, 400, 300), OnePixelPng());
        var word = new ScreenTextBlock
        {
            Id = "word", Text = "Meet", Bounds = new RectD(-9_900, 100, 40, 20), DisplayId = 0, Source = ScreenTextSource.Ocr,
        };
        var window = new ScreenTextOverlayWindow(snapshot, new ScreenTextSelectionState([word]), () => { }, () => { }, () => { });
        window.Show();
        try
        {
            await Dispatcher.Yield(DispatcherPriority.ApplicationIdle);
            // What takes the mouse there. Without it, a press beside a word goes nowhere.
            Assert.NotNull(((UIElement)window.Content).InputHitTest(new Point(5, 5)));
        }
        finally
        {
            window.CloseFromController();
        }
    });

    private static byte[] OnePixelPng()
    {
        var pixel = BitmapSource.Create(1, 1, 96, 96, PixelFormats.Bgra32, null, new byte[4], 4);
        var encoder = new PngBitmapEncoder { Frames = { BitmapFrame.Create(pixel) } };
        using var stream = new MemoryStream();
        encoder.Save(stream);
        return stream.ToArray();
    }
}
