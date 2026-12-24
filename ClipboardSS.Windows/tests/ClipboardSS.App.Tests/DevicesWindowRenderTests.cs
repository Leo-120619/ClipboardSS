using System.Windows;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using ClipboardSS.App.UI;
using Wpf.Ui.Appearance;

namespace ClipboardSS.App.Tests;

/// <summary>
/// Draws the Devices window in every state it can be in, and the other windows. What it says is tested in
/// DeviceRowsTests; this shows that it can be drawn, since a mistake in XAML only comes to light then. To look
/// at the pictures, set DEVICES_PICTURES to a folder. Mirrors DevicesViewRenderTests.swift.
/// </summary>
public sealed class DevicesWindowRenderTests
{
    public static MatrixTheoryData<DevicesPageState, bool> States => new(Enum.GetValues<DevicesPageState>(), [false, true]);

    [Theory, MemberData(nameof(States))]
    public Task EveryStateCanBeDrawn(DevicesPageState state, bool isDark) => UiThread.RunAsync(async () =>
    {
        var theme = isDark ? ApplicationTheme.Dark : ApplicationTheme.Light;
        ApplicationThemeManager.Apply(theme);
        using var app = new SampleApp();
        var window = await app.OpenAsync(state);
        // The main window switches to the theme of Windows when it opens.
        if (ApplicationThemeManager.GetAppTheme() != theme) ApplicationThemeManager.Apply(theme);
        // Until what the page does when it appears is done.
        await Task.Delay(300);
        await Dispatcher.Yield(DispatcherPriority.ApplicationIdle);

        var picture = Draw(window);
        Assert.True(ColourCount(picture) > 4);
        if (UiThread.TakeBindingErrors() is { Length: > 0 } errors) Assert.Fail(errors);
        CheckSpokenNames(window);
        if (Environment.GetEnvironmentVariable("DEVICES_PICTURES") is { Length: > 0 } folder)
            Save(picture, Path.Combine(folder, $"{state}-{(isDark ? "dark" : "light")}.png"));
    });

    [Fact]
    public Task DoneClosesTheTextOfAScreenshot() => UiThread.RunAsync(async () =>
    {
        using var app = new SampleApp();
        var window = await app.OpenAsync(DevicesPageState.ScreenshotText);
        IInvokeProvider done = Parts(window).OfType<ButtonAutomationPeer>().Single(button => button.GetName() == "Done");
        done.Invoke();
        await Dispatcher.Yield(DispatcherPriority.ApplicationIdle);
        Assert.False(window.IsVisible);
    });

    [Fact]
    public Task AFileThatIsGoneWithItsFolderIsNotLookedForElsewhere() => UiThread.RunAsync(async () =>
    {
        using var app = new SampleApp();
        var window = await app.OpenAsync(DevicesPageState.Activity);
        app.LoseReceivedFiles();
        IInvokeProvider show = Parts(window).OfType<ButtonAutomationPeer>()
            .Single(button => button.GetName() == "Show Boarding pass.pdf in its folder");
        show.Invoke();
        await Dispatcher.Yield(DispatcherPriority.ApplicationIdle);
        Assert.Equal("The file is no longer there.", ((TextBlock)window.FindName("ErrorText")).Text);
    });

    /// <summary>What the window shows, at two pixels per unit. Its frame belongs to Windows.</summary>
    private static RenderTargetBitmap Draw(Window window)
    {
        var content = (FrameworkElement)window.Content;
        var size = content.RenderSize;
        var background = new DrawingVisual();
        using (var context = background.RenderOpen())
            context.DrawRectangle((Brush)window.FindResource("ApplicationBackgroundBrush"), null, new Rect(size));
        var picture = new RenderTargetBitmap((int)(size.Width * 2), (int)(size.Height * 2), 192, 192, PixelFormats.Pbgra32);
        picture.Render(background);
        picture.Render(content);
        return picture;
    }

    /// <summary>What a screen reader calls the parts of the window.</summary>
    private static void CheckSpokenNames(Window window)
    {
        var parts = Parts(window).ToArray();
        // An entry of a list that has no name goes by its code: "ClipListEntry { Section = …".
        Assert.DoesNotContain(parts.Select(part => part.GetName()),
            name => name.Contains('{') || name.StartsWith("ClipboardSS.", StringComparison.Ordinal));
        Assert.DoesNotContain(parts.Where(part => part.IsKeyboardFocusable() && part.GetName() == "")
            .Select(part => $"{part.GetClassName()} {part.GetAutomationId()}"), _ => true);
        if (window is MainWindow)
            Assert.Contains(parts, part => part.IsKeyboardFocusable() && part.GetName() == "Text clip: Meet at 7, table for four");
    }

    private static IEnumerable<AutomationPeer> Parts(Window window)
    {
        return WithParts(UIElementAutomationPeer.CreatePeerForElement(window));

        static IEnumerable<AutomationPeer> WithParts(AutomationPeer part) =>
            (part.GetChildren() ?? []).SelectMany(WithParts).Prepend(part);
    }

    private static int ColourCount(BitmapSource picture)
    {
        var pixels = new int[picture.PixelWidth * picture.PixelHeight];
        picture.CopyPixels(pixels, picture.PixelWidth * sizeof(int), 0);
        return pixels.Distinct().Count();
    }

    private static void Save(BitmapSource picture, string path)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var encoder = new PngBitmapEncoder { Frames = { BitmapFrame.Create(picture) } };
        using var file = File.Create(path);
        encoder.Save(file);
    }
}
