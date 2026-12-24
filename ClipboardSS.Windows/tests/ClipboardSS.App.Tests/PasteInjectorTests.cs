using System.Diagnostics;
using System.Runtime.InteropServices;
using ClipboardSS.App.UI;
using ClipboardSS.App.Win32;

namespace ClipboardSS.App.Tests;

public sealed class PasteInjectorTests
{
    [Fact]
    public Task PastesIntoTheAppThatIsInFrontAndLeavesItsSizeAlone() => UiThread.RunAsync(async () =>
    {
        using var app = new SampleApp();
        var window = (MainWindow)await app.OpenAsync(DevicesPageState.MainWindow);
        using var first = await Notepad.StartAsync();
        using var injector = new PasteInjector();
        // ClipboardSS stays open while the user goes on to another app.
        using var second = await Notepad.StartAsync();
        _ = ShowWindow(second.Window, 3 /* SW_MAXIMIZE */);
        await UntilAsync(() => IsZoomed(second.Window));

        // The search box takes the focus.
        window.Activate();
        app.Model.CopyText("Meet at 7");
        await injector.PasteAsync(window, new PasteRequest(app.Model.Clips[0], PasteMode.KeepWindowOpen));

        await UntilAsync(() => second.Text == "Meet at 7");
        Assert.Equal(("Meet at 7", ""), (second.Text, first.Text));
        Assert.True(IsZoomed(second.Window));
        Assert.True(window.IsVisible);
    });

    private static async Task UntilAsync(Func<bool> condition)
    {
        for (var attempt = 0; attempt < 50 && !condition(); attempt++) await Task.Delay(100);
    }

    /// <summary>Another app, in front.</summary>
    private sealed class Notepad : IDisposable
    {
        private readonly Process _process = Process.Start("notepad.exe");

        public IntPtr Window { get; private set; }

        public string Text
        {
            get
            {
                var text = new char[1000];
                return new string(text, 0, (int)SendMessage(GetWindow(Window, 5 /* GW_CHILD */), 0x000D /* WM_GETTEXT */, text.Length, text));
            }
        }

        public static async Task<Notepad> StartAsync()
        {
            var notepad = new Notepad();
            await UntilAsync(() =>
            {
                notepad._process.Refresh();
                return notepad._process.MainWindowHandle != IntPtr.Zero && NativeMethods.GetForegroundWindow() == notepad._process.MainWindowHandle;
            });
            notepad.Window = notepad._process.MainWindowHandle;
            Assert.Equal(notepad.Window, NativeMethods.GetForegroundWindow());
            return notepad;
        }

        public void Dispose()
        {
            _process.Kill();
            _process.Dispose();
        }
    }

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ShowWindow(IntPtr window, int command);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool IsZoomed(IntPtr window);

    [DllImport("user32.dll")]
    private static extern IntPtr GetWindow(IntPtr window, uint relation);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr SendMessage(IntPtr window, uint message, nint wordParameter, [Out] char[] longParameter);
}
