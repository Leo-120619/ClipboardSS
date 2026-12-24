using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;
using ClipboardSS.App.Capture;
using ClipboardSS.Core.Selection;

namespace ClipboardSS.App.Tests;

public sealed class ScreenTextOverlayWindowTests
{
    [Fact]
    public Task DragCanStartBesideTheText() => WithOverlay((_, page) =>
    {
        // What takes the mouse there. Without it, a press beside a word goes nowhere.
        Assert.NotNull(page.InputHitTest(new Point(5, 5)));
    });

    [Fact]
    public Task AClickSelectsAWordAndADoubleClickItsLine() => WithOverlay((selection, page) =>
    {
        void Click(string? id, int count = 1)
        {
            Raise(page.Children.OfType<Border>().SingleOrDefault(border => id is not null && id.Equals(border.Tag)) ?? (UIElement)page,
                Mouse.PreviewMouseDownEvent, count);
            // The page has taken the mouse by now, so the release comes from there, and is never a second one.
            Raise(page, Mouse.PreviewMouseUpEvent, 1);
        }

        Click("Meet");
        Assert.Equal(["Meet"], selection.SelectedIds);
        Click("at", count: 2);
        Assert.Equal(["Meet", "at"], selection.SelectedIds.Order(StringComparer.Ordinal));
        Click(null);
        Assert.Empty(selection.SelectedIds);
    });

    private static void Raise(UIElement element, RoutedEvent type, int clickCount)
    {
        var args = new MouseButtonEventArgs(Mouse.PrimaryDevice, Environment.TickCount, MouseButton.Left) { RoutedEvent = type };
        typeof(MouseButtonEventArgs).GetProperty(nameof(args.ClickCount))!.SetValue(args, clickCount);
        element.RaiseEvent(args);
    }

    /// <summary>A screen that says "Meet at", next to the real ones.</summary>
    private static Task WithOverlay(Action<ScreenTextSelectionState, Canvas> check) => UiThread.RunAsync(async () =>
    {
        var snapshot = new ScreenSnapshot(0, new PhysicalRect(-10_000, 0, 400, 300), SamplePicture.Png());
        var selection = new ScreenTextSelectionState(new[] { ("Meet", -9_900), ("at", -9_850) }.Select(word => new ScreenTextBlock
        {
            Id = word.Item1, Text = word.Item1, Bounds = new RectD(word.Item2, 100, 40, 20), DisplayId = 0, LineId = "line",
            Source = ScreenTextSource.Ocr,
        }));
        var window = new ScreenTextOverlayWindow(snapshot, selection, () => { }, () => { }, () => { });
        window.Show();
        try
        {
            await Dispatcher.Yield(DispatcherPriority.ApplicationIdle);
            check(selection, (Canvas)window.Content);
        }
        finally
        {
            window.CloseFromController();
        }
    });
}
