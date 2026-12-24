using System.Windows;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using ClipboardSS.App.Net;
using ClipboardSS.App.Notifications;
using ClipboardSS.App.Pairing;
using ClipboardSS.App.Settings;
using ClipboardSS.App.UI;
using ClipboardSS.App.Win32;
using ClipboardSS.Core.Crypto;
using ClipboardSS.Core.Models;
using ClipboardSS.Core.Protocol;
using ClipboardSS.Core.Selection;
using ClipboardSS.Core.Storage;
using ClipboardSS.Core.Sync;
using Wpf.Ui.Appearance;

namespace ClipboardSS.App.Tests;

public enum DevicesPageState { NoDevices, Devices, Activity, Problems, SyncPaused, EnterCode, ShowCode, CodeEnded, CompareNumbers, MainWindow, SendTo, ScreenshotText, Preferences }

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

    /// <summary>The app with sample devices, on a network that exists only here.</summary>
    private sealed class SampleApp : IDeviceNetwork, IPeerTransport, IPairKeyStorage, IReceivedFileNotificationService
    {
        private const string PhoneHost = "192.168.1.31";
        private const string PcHost = "192.168.1.20";
        private static readonly byte[] PairKey = Enumerable.Repeat((byte)5, 32).ToArray();
        private readonly string _directory = Path.Combine(Path.GetTempPath(), $"ClipboardSSTests-{Guid.NewGuid():N}");
        private readonly Dictionary<Guid, byte[]> _keys = [];
        /// <summary>How each host answers a check; one that is not listed does not.</summary>
        private readonly Dictionary<string, PingOutcome> _answers = [];
        private readonly ClipStore _store;
        private readonly SettingsStore _settings;
        private readonly PairedDeviceStore _pairedStore;
        private readonly FileReceiver _files;
        private readonly DeviceManager _devices;
        private readonly ClipboardInterop _clipboard = new();
        private readonly AppModel _model;
        /// <summary>Starts three hours ago, so that there is something to tell.</summary>
        private DateTimeOffset _now = DateTimeOffset.UtcNow.AddHours(-3);
        private Action? _close;

        public SampleApp()
        {
            var identity = new DeviceIdentity(Guid.NewGuid(), "Surface Laptop");
            _store = new ClipStore(_directory);
            _settings = new SettingsStore(_directory);
            _pairedStore = new PairedDeviceStore(Path.Combine(_directory, "paired-devices.json"), this);
            _files = new FileReceiver(Path.Combine(_directory, "Transfers"), () => Path.Combine(_directory, "Downloads"),
                () => _now, () => long.MaxValue);
            _devices = new DeviceManager(
                _pairedStore,
                new ClipSender(identity, _pairedStore, this, _directory),
                new FileSender(identity, _pairedStore, this),
                _files,
                this,
                Path.Combine(_directory, "activity.json"),
                Path.Combine(_directory, "FolderStaging"),
                () => _now);
            _model = new AppModel(_store, _clipboard, new PairingCoordinator(identity, _pairedStore, this), _devices, _files,
                new MdnsService(identity), this, _settings, this);
        }

        public async Task<Window> OpenAsync(DevicesPageState state)
        {
            switch (state)
            {
                case DevicesPageState.Devices:
                    var phone = await ExchangeAsync();
                    await ReceiveAsync("Holiday video.mov", 42_000_000, phone, chunks: 4);
                    break;
                case DevicesPageState.Activity:
                    await ExchangeAsync(withPc: false);
                    break;
                case DevicesPageState.Problems:
                    await HaveProblemsAsync();
                    break;
                case DevicesPageState.SyncPaused:
                    await ExchangeAsync();
                    await _devices.SetSyncPausedAsync(true);
                    break;
                case DevicesPageState.MainWindow:
                    await ExchangeAsync();
                    var main = new MainWindow(_model, _settings);
                    _close = main.CloseForExit;
                    return await ShowAsync(main);
                case DevicesPageState.SendTo:
                    await ExchangeAsync();
                    var target = new ShareTargetWindow(_model, ["Boarding pass.pdf", "Holiday video.mov"]);
                    _close = target.Close;
                    return await ShowAsync(target);
                case DevicesPageState.ScreenshotText:
                    var text = new ScreenshotReviewWindow(_model, SamplePicture.Png(),
                        [new OcrTextBlock("0", "Meet at 7"), new OcrTextBlock("1", "Table for four")]);
                    _close = text.Close;
                    return await ShowAsync(text);
                case DevicesPageState.Preferences:
                    var hotKeys = new HotKeyManager();
                    var preferences = new PreferencesWindow(_settings, hotKeys);
                    _close = () => { preferences.CloseForExit(); hotKeys.Dispose(); };
                    return await ShowAsync(preferences);
            }

            var window = new DevicesWindow(_model);
            _close = window.CloseForExit;
            await ShowAsync(window);
            if (state < DevicesPageState.EnterCode) return window;
            // As the user gets there.
            Click(window, "AddButton");
            if (state == DevicesPageState.EnterCode) return window;
            ((ToggleButton)window.FindName("ShowCodeChoice")).IsChecked = true;
            Click(window, "ShowCodeChoice");
            if (state == DevicesPageState.CodeEnded) await ReceivePairingAsync(PairRevealOutcome.Invalid);
            if (state == DevicesPageState.CompareNumbers) await ReceivePairingAsync(PairRevealOutcome.Ok);
            return window;
        }

        public void LoseReceivedFiles() => Directory.Delete(Path.Combine(_directory, "Downloads"), true);

        private static async Task<Window> ShowAsync(Window window)
        {
            var rendered = new TaskCompletionSource();
            window.ContentRendered += (_, _) => rendered.TrySetResult();
            window.WindowStartupLocation = WindowStartupLocation.Manual;
            window.Left = -10_000;
            window.ShowInTaskbar = window.ShowActivated = false;
            window.Show();
            await rendered.Task;
            return window;
        }

        private static void Click(Window window, string button) =>
            ((ButtonBase)window.FindName(button)).RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));

        private async Task<Guid> PairAsync(string name, string host, PingOutcome answer = PingOutcome.Alive)
        {
            var id = Guid.NewGuid();
            _answers[host] = answer;
            _pairedStore.AddDevice(new PairedDevice(id, name, host), PairKey);
            await _devices.NotePairedAsync(id);
            return id;
        }

        /// <summary>A phone that is connected, and a PC that went away an hour after it sent something.</summary>
        private async Task<Guid> ExchangeAsync(bool withPc = true)
        {
            var phone = await PairAsync("Pixel 9", PhoneHost);
            if (withPc)
            {
                var pc = await PairAsync("Desk PC", PcHost);
                _devices.NoteClipReceived(Clip(ClipType.Image), pc);
                _now += TimeSpan.FromMinutes(60);
                _answers.Remove(PcHost);
                await _devices.CheckDeviceAsync(pc);
            }
            _now += TimeSpan.FromMinutes(50);
            await _devices.SendClipAsync(_store.AddText("Meet at 7, table for four"));
            await ReceiveAsync("Boarding pass.pdf", 245_760, phone);
            _now += TimeSpan.FromMinutes(20);
            await ReceiveAsync("Scan 0042.tiff", 9_437_184, phone, isDamaged: true);
            _now = DateTimeOffset.UtcNow.AddMinutes(-4);
            _devices.NoteClipReceived(Clip(ClipType.Text), phone);
            _now += TimeSpan.FromMinutes(4);
            _devices.NoteContact(phone, PhoneHost);
            await _devices.CheckAllAsync();
            return phone;
        }

        private static ClipPayload Clip(ClipType type) => new()
        {
            Id = Guid.NewGuid(),
            Type = type,
            CreatedAt = DateTimeOffset.UtcNow,
            PreviewText = "",
            ContentHash = "",
            SourceDeviceName = "",
        };

        /// <summary>Takes in a file, or only its first <paramref name="chunks"/>.</summary>
        private async Task ReceiveAsync(string name, int size, Guid from, int? chunks = null, bool isDamaged = false)
        {
            const int chunkSize = FileTransferConstants.MaxChunkSize;
            var (id, content, count) = (Guid.NewGuid().ToString("D"), new byte[size], (size + chunkSize - 1) / chunkSize);
            var hash = isDamaged ? "" : await ContentHasher.FileHashAsync(new MemoryStream(content));
            var offer = new FileOfferPayload(id, name, size, "application/octet-stream", hash, chunkSize, count, _now, "");
            Assert.Equal(200, (await _files.OfferAsync(offer, PairKey, from)).StatusCode);
            var key = FileTransferCrypto.DeriveFileKey(PairKey, id);
            for (var index = 0; index < (chunks ?? count); index++)
            {
                var start = index * chunkSize;
                var body = FileTransferCrypto.SealChunk(key, index, content.AsSpan(start, Math.Min(chunkSize, size - start)));
                Assert.Equal(200, (await _files.ChunkAsync(id, index, body)).StatusCode);
            }
            if (chunks is null) await _files.FinishAsync(id, from);
        }

        private async Task HaveProblemsAsync()
        {
            await PairAsync("Old laptop", "192.168.1.41", PingOutcome.UpgradeRequired);
            var firewalled = await PairAsync("Desk PC", PcHost, PingOutcome.Unverified);
            await PairAsync("Pixel 9", PhoneHost, PingOutcome.NotPaired);
            await _devices.SetDevicePausedAsync(await PairAsync("Tablet", "192.168.1.33"), true);
            _now = DateTimeOffset.UtcNow;
            _devices.NoteContact(firewalled, PcHost);
            _model.ReportError("Not sent to Desk PC. It could not be reached.");
        }

        /// <summary>
        /// The other device entered the code this one shows. Both show a number now, or the code is spent
        /// because the device did not keep to what it announced.
        /// </summary>
        private async Task ReceivePairingAsync(PairRevealOutcome expected)
        {
            var (id, session, salt) = (Guid.NewGuid(), new PairingSession(), PairingSession.RandomSalt());
            var commitment = PairingSession.Commitment(session.EphemeralPublicKey, salt);
            await _model.PairingCoordinator.HandlePairStartAsync(
                new PairStartRequest(id, "Pixel 9", Convert.ToBase64String(commitment)), PhoneHost, CancellationToken.None);
            if (expected != PairRevealOutcome.Ok) salt = PairingSession.RandomSalt();
            var outcome = await _model.PairingCoordinator.HandlePairRevealAsync(
                new PairRevealRequest(id, Convert.ToBase64String(session.EphemeralPublicKey), Convert.ToBase64String(salt)),
                CancellationToken.None);
            Assert.Equal(expected, outcome);
        }

        IReadOnlyList<Peer> IDeviceNetwork.VisiblePeers => [];
        Task<PingOutcome> IDeviceNetwork.PingAsync(string host, Guid deviceId, byte[] pairKey, CancellationToken cancellationToken) =>
            Task.FromResult(_answers.GetValueOrDefault(host, PingOutcome.Unverified));
        Task<IReadOnlyList<Peer>> IDeviceNetwork.SweepAsync(CancellationToken cancellationToken) =>
            Task.FromResult<IReadOnlyList<Peer>>(
                [new Peer(Guid.NewGuid(), "Pixel 9", PhoneHost, 51888), new Peer(Guid.NewGuid(), "Desk PC", PcHost, 51888)]);

        /// <summary>Every device takes every clip.</summary>
        Task<byte[]> IPeerTransport.SendAsync(byte[] data, Peer peer, TimeSpan? timeout, CancellationToken cancellationToken) =>
            Task.FromResult(HttpCodec.EncodeResponse(new HttpResponse(200, new Dictionary<string, string>(), "{\"status\":\"ok\"}"u8.ToArray())));

        void IPairKeyStorage.StoreKey(ReadOnlySpan<byte> key, Guid deviceId) => _keys[deviceId] = key.ToArray();
        byte[]? IPairKeyStorage.GetKey(Guid deviceId) => _keys.GetValueOrDefault(deviceId);
        void IPairKeyStorage.DeleteKey(Guid deviceId) => _keys.Remove(deviceId);

        void IReceivedFileNotificationService.Initialize() { }
        void IReceivedFileNotificationService.ShowReceivedFile(string savedPath, string deviceName) { }

        public void Dispose()
        {
            _close?.Invoke();
            _model.Dispose();
            _clipboard.Dispose();
            if (Directory.Exists(_directory)) Directory.Delete(_directory, true);
        }
    }
}
