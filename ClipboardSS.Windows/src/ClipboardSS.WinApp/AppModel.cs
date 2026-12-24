using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Windows;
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
using ClipboardSS.Core.Storage;
using ClipboardSS.Core.Sync;

namespace ClipboardSS.App;

public sealed class AppModel : INotifyPropertyChanged, IClipServerBackend, IDisposable
{
    private readonly ClipboardInterop _clipboard;
    private readonly ClipboardMonitor _monitor;
    private readonly ClipboardWriter _writer;
    private readonly ClipReceiver _receiver;
    private readonly FileReceiver _fileReceiver;
    private readonly SettingsStore _settings;
    private readonly IReceivedFileNotificationService _receivedFileNotifications;
    private readonly MdnsService _mdns;
    private readonly IDeviceNetwork _network;
    private readonly Dispatcher _dispatcher = Dispatcher.CurrentDispatcher;
    /// <summary>1 while <see cref="DevicesChanged"/> is on its way to the UI thread.</summary>
    private int _devicesChangePending;
    private CancellationTokenSource? _clipboardDebounce;
    /// <summary>Cancels in-flight clip sends only when the app shuts down.</summary>
    private readonly CancellationTokenSource _lifetime = new();
    private string? _lastError;
    private IReadOnlyList<Peer> _sweptPeers = [];
    private bool _isScanning;
    private bool _disposed;
    private readonly ReceiveBatchDestination _receiveBatch = new();
    /// <summary>Received files that wait until the user has said where to save them.</summary>
    private readonly List<DeviceActivity> _awaitingFolder = [];
    private bool _isAskingForFolder;

    public AppModel(
        ClipStore store,
        ClipboardInterop clipboard,
        PairingCoordinator pairingCoordinator,
        DeviceManager devices,
        FileReceiver fileReceiver,
        MdnsService mdns,
        IDeviceNetwork network,
        SettingsStore settings,
        IReceivedFileNotificationService receivedFileNotifications)
    {
        Store = store;
        PairingCoordinator = pairingCoordinator;
        Devices = devices;
        _clipboard = clipboard;
        _monitor = new ClipboardMonitor(clipboard, store);
        _writer = new ClipboardWriter(clipboard, store, _monitor);
        _receiver = new ClipReceiver(store, clipboard, _monitor, new WicImageValidator());
        _fileReceiver = fileReceiver;
        _mdns = mdns;
        _network = network;
        _settings = settings;
        _receivedFileNotifications = receivedFileNotifications;
        _clipboard.Changed += ClipboardChanged;
        Devices.Changed += QueueDevicesChanged;
        // Raised by the thread that is still answering the sender: a dialog must not hold it up.
        Devices.FileReceived += received => _dispatcher.BeginInvoke(() => ProcessReceivedFileAsync(received));
        Devices.Failed += message => _dispatcher.BeginInvoke(() => LastError = message);
        _mdns.PeersChanged += (_, _) =>
        {
            PairingStateChanged?.Invoke(this, EventArgs.Empty);
            _ = Devices.CheckAllAsync();
        };
        PairingCoordinator.HostingChanged += (_, _) => PairingStateChanged?.Invoke(this, EventArgs.Empty);
        PairingCoordinator.DevicePaired += device =>
        {
            _ = Devices.NotePairedAsync(device.Id);
            _dispatcher.BeginInvoke(() => DevicePaired?.Invoke(device));
        };
    }

    public event PropertyChangedEventHandler? PropertyChanged;
    public event EventHandler? StateChanged;
    /// <summary>What the Devices window shows changed. Raised on the UI thread, once for many small changes.</summary>
    public event EventHandler? DevicesChanged;
    /// <summary>A device was just paired. Raised on the UI thread.</summary>
    public event Action<PairedDevice>? DevicePaired;
    /// <summary>The hosted code, a number to compare or the devices nearby changed; raised on any thread.</summary>
    public event EventHandler? PairingStateChanged;
    public event EventHandler? DevicesRequested;
    public event Action<PasteRequest>? PasteRequested;
    public ClipStore Store { get; }
    public PairingCoordinator PairingCoordinator { get; }
    public DeviceManager Devices { get; }
    public IReadOnlyList<ClipItem> Clips => Store.Items;
    public IReadOnlyList<PairedDevice> PairedDevices => PairingCoordinator.PairedStore.Devices;

    public string? LastError
    {
        get => _lastError;
        private set
        {
            if (_lastError == value) return;
            _lastError = value;
            OnPropertyChanged();
        }
    }

    public bool IsSyncPaused
    {
        get => Devices.IsSyncPaused;
        set => _ = Devices.SetSyncPausedAsync(value);
    }

    /// <summary>The question for the first file received. Tests answer it themselves.</summary>
    internal Func<MessageBoxResult> AskForReceivePreference { get; set; } = () => MessageBox.Show(
        "Where should ClipboardSS save received files?\n\nYes: keep using Downloads\nNo: choose a folder\nCancel: ask every time",
        "Received files", MessageBoxButton.YesNoCancel, MessageBoxImage.Question);

    /// <summary>The dialog for a folder: null when it was dismissed. Tests answer it themselves.</summary>
    internal Func<string?> ChooseFolder { get; set; } = () =>
    {
        var dialog = new Microsoft.Win32.OpenFolderDialog { Title = "Choose where to save received files" };
        return dialog.ShowDialog(Application.Current.MainWindow) == true ? dialog.FolderName : null;
    };

    /// <summary>Where received files go, for the Devices window.</summary>
    public string ReceiveDestinationNote => _settings.Current switch
    {
        { ReceiveDestinationMode: ReceiveDestinationMode.Ask } => "You are asked where to save each file you receive.",
        { ReceiveDestinationMode: ReceiveDestinationMode.Folder, ReceiveDestinationPath: { Length: > 0 } path } =>
            $"Files you receive are saved to {path}.",
        _ => "Files you receive are saved to Downloads.",
    };

    public void Start()
    {
        _ = _mdns.Start();
        Devices.Start();
        Refresh();
    }

    public void Refresh()
    {
        try
        {
            Store.CleanupExpiredClips();
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
        {
            // A picture is still in use. Its clip stays listed, and the next refresh tries again.
        }

        OnPropertyChanged(nameof(Clips));
        StateChanged?.Invoke(this, EventArgs.Empty);
    }

    public void Copy(ClipItem clip)
    {
        _ = TryCopy(clip);
    }

    public void CopyText(string text)
    {
        try
        {
            _clipboard.ClearContents();
            _clipboard.WriteText(text);
        }
        catch (Exception exception)
        {
            LastError = exception.Message;
        }
    }

    public ClipItem AddScreenshot(byte[] pngData)
    {
        var clip = Store.AddImageData(pngData, "png", "Screenshot");
        Refresh();
        return clip;
    }

    public void Paste(ClipItem clip, PasteMode mode)
    {
        if (TryCopy(clip)) PasteRequested?.Invoke(new PasteRequest(clip, mode));
    }

    private bool TryCopy(ClipItem clip)
    {
        try
        {
            _writer.Copy(clip);
            Refresh();
            return true;
        }
        catch (Exception exception)
        {
            LastError = exception.Message;
            return false;
        }
    }

    public void ReportError(string message) => LastError = message;
    public void ClearError() => LastError = null;

    public void Delete(ClipItem clip) => Change(() => Store.Delete(clip.Id));

    public void SetPinned(ClipItem clip, bool pinned) => Change(() => Store.SetPinned(clip.Id, pinned));

    private void Change(Action change)
    {
        try
        {
            change();
            Refresh();
        }
        catch (Exception exception)
        {
            LastError = exception.Message;
        }
    }

    public string ShowPairingCode() => PairingCoordinator.StartHosting();
    public void StopHostingCode() => PairingCoordinator.StopHosting();

    /// <summary>Devices the user can pick to pair with: discovered, not paired yet, and on protocol v2.</summary>
    public IReadOnlyList<Peer> PairingCandidates
    {
        get
        {
            var paired = PairedDevices.Select(device => device.Id).ToHashSet();
            return _mdns.Peers.Concat(_sweptPeers)
                .DistinctBy(peer => peer.Id)
                .Where(peer => !peer.NeedsUpdate && !paired.Contains(peer.Id))
                .ToArray();
        }
    }

    public bool IsScanning => _isScanning;

    /// <summary>Sweeps the local subnet for devices mDNS missed, so the user can pick one to pair with.</summary>
    public async Task ScanForDevicesAsync(CancellationToken cancellationToken = default)
    {
        if (_isScanning) return;
        _isScanning = true;
        PairingStateChanged?.Invoke(this, EventArgs.Empty);
        try
        {
            _sweptPeers = await _network.SweepAsync(cancellationToken);
        }
        finally
        {
            _isScanning = false;
            PairingStateChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    /// <summary>
    /// Starts pairing with the one device the user selected. On success both screens show a number;
    /// the user then calls <see cref="ConfirmJoinAsync"/> or <see cref="CancelJoin"/>.
    /// </summary>
    public async Task<bool> JoinWithCodeAsync(string code, Peer peer, CancellationToken cancellationToken = default)
    {
        if (code.Length != 6 || code.Any(character => !char.IsAsciiDigit(character)))
        {
            LastError = "Enter a 6-digit pairing code.";
            return false;
        }

        LastError = null;
        try
        {
            await PairingCoordinator.StartPairingAsync(peer, code, cancellationToken);
            return true;
        }
        catch (PairingCancelledException)
        {
            // The user cancelled here; nothing to report.
            return false;
        }
        catch (Exception exception) when (!cancellationToken.IsCancellationRequested)
        {
            LastError = PairingCoordinator.JoinErrorMessage(exception);
            return false;
        }
    }

    /// <summary>The user confirmed the numbers match on this device.</summary>
    public async Task<bool> ConfirmJoinAsync(CancellationToken cancellationToken = default)
    {
        LastError = null;
        try
        {
            await PairingCoordinator.ConfirmPairingAsync(cancellationToken);
            return true;
        }
        catch (PairingCancelledException)
        {
            // The user cancelled here; nothing to report.
            return false;
        }
        catch (Exception exception) when (!cancellationToken.IsCancellationRequested)
        {
            LastError = PairingCoordinator.JoinErrorMessage(exception);
            return false;
        }
    }

    public void CancelJoin() => _ = PairingCoordinator.CancelPairingAsync();
    public void ConfirmHostedPairing() => PairingCoordinator.ConfirmHostedPairing();
    public void CancelHostedPairing() => PairingCoordinator.CancelHostedPairing();

    /// <summary>Files dropped on the main window go straight to the one device that can be reached.</summary>
    public async Task HandleDroppedFilesAsync(string[] paths)
    {
        var files = paths.Where(path => File.Exists(path) || Directory.Exists(path)).ToArray();
        if (files.Length == 0) return;
        var snapshot = Devices.Snapshot();
        var targets = snapshot.Devices.Where(device => device.IsReachable).Select(device => device.Device).ToArray();
        if (targets.Length == 1)
        {
            if (await Devices.SendFilesAsync(files, targets[0].Id) is { } reason)
                ReportError($"Not sent to {targets[0].Name}. {reason}");
            return;
        }
        ReportError(snapshot switch
        {
            { IsSyncPaused: true } => DeviceManager.SyncPausedMessage,
            { Devices.Count: 0 } => "Add a device in Devices first, then drop the file again.",
            _ when targets.Length == 0 =>
                "None of your devices could be reached. Open ClipboardSS on one, then drop the file again.",
            _ => "Choose Send file next to a device in Devices.",
        });
        if (targets.Length > 1) DevicesRequested?.Invoke(this, EventArgs.Empty);
    }

    public byte[]? GetPairKey(Guid deviceId) => PairingCoordinator.PairedStore.GetKey(deviceId);
    /// <summary>False while the device or all of sync is paused: the router then refuses clips and files with 401.</summary>
    public bool IsConnected(Guid deviceId) => Devices.Accepts(deviceId);
    public void NoteContact(Guid deviceId, string remoteHost) => Devices.NoteContact(deviceId, remoteHost);

    public ReceiveResult Receive(ClipPayload payload, Guid sourceDeviceId, DateTimeOffset sentAt)
    {
        var received = _dispatcher.Invoke(() =>
        {
            var result = _receiver.Receive(payload, sourceDeviceId, sentAt);
            Refresh();
            return result;
        });
        Devices.NoteClipReceived(payload, sourceDeviceId);
        return received;
    }

    public Task<FileReceiveResult> HandleFileOfferAsync(FileOfferPayload offer, byte[] pairKey, Guid sourceDeviceId, CancellationToken cancellationToken) =>
        _fileReceiver.OfferAsync(offer, pairKey, sourceDeviceId, cancellationToken);
    public Task<FileReceiveResult> HandleFileChunkAsync(string transferId, int chunkIndex, byte[] body, CancellationToken cancellationToken) =>
        _fileReceiver.ChunkAsync(transferId, chunkIndex, body, cancellationToken);
    public Task<FileReceiveResult> HandleFileFinishAsync(string transferId, Guid sourceDeviceId, CancellationToken cancellationToken) =>
        _fileReceiver.FinishAsync(transferId, sourceDeviceId, cancellationToken);
    public Task<FileReceiveResult> HandleFileCancelAsync(string transferId, Guid sourceDeviceId, CancellationToken cancellationToken) =>
        _fileReceiver.CancelAsync(transferId, sourceDeviceId, cancellationToken);

    public Task<PairStartResponse> HandlePairStartAsync(
        PairStartRequest request,
        string remoteHost,
        CancellationToken cancellationToken) =>
        PairingCoordinator.HandlePairStartAsync(request, remoteHost, cancellationToken);

    public Task<PairRevealOutcome> HandlePairRevealAsync(
        PairRevealRequest request,
        CancellationToken cancellationToken) =>
        PairingCoordinator.HandlePairRevealAsync(request, cancellationToken);

    public Task<PairConfirmOutcome> HandlePairConfirmAsync(
        PairConfirmRequest request,
        CancellationToken cancellationToken) =>
        PairingCoordinator.HandlePairConfirmAsync(request, cancellationToken);

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _clipboard.Changed -= ClipboardChanged;
        _clipboardDebounce?.Cancel();
        _clipboardDebounce?.Dispose();
        _lifetime.Cancel();
        Devices.Changed -= QueueDevicesChanged;
        Devices.Dispose();
        _mdns.Dispose();
        _fileReceiver.Dispose();
    }

    private void ClipboardChanged(object? sender, EventArgs args)
    {
        _clipboardDebounce?.Cancel();
        _clipboardDebounce?.Dispose();
        var cancellation = new CancellationTokenSource();
        _clipboardDebounce = cancellation;
        _ = DebounceClipboardAsync(cancellation.Token);
    }

    private async Task DebounceClipboardAsync(CancellationToken cancellationToken)
    {
        try
        {
            await Task.Delay(TimeSpan.FromMilliseconds(300), cancellationToken);
            // The debounce token only covers the wait above. Windows often raises a second clipboard
            // update for one copy; that must not cancel the send the first one started, because the
            // monitor takes it for the same copy and the clip would never be sent.
            await await _dispatcher.InvokeAsync(() => ProcessClipboardChangeAsync(_lifetime.Token));
        }
        catch (OperationCanceledException)
        {
        }
    }

    private async Task ProcessClipboardChangeAsync(CancellationToken cancellationToken)
    {
        if (IsSyncPaused)
        {
            _monitor.IgnoreCurrentChange();
            return;
        }

        ClipItem? clip;
        try
        {
            clip = _monitor.Poll();
        }
        catch (Exception exception)
        {
            LastError = $"Clipboard read failed: {exception.Message}";
            return;
        }

        if (clip is null) return;
        Refresh();
        try
        {
            var report = await Devices.SendClipAsync(
                clip, cancellationToken, notice => _dispatcher.BeginInvoke(() => LastError = notice));
            var failures = report.Deliveries.Where(delivery => delivery.Outcome != ClipDeliveryOutcome.Delivered).ToArray();
            SyncLog.Write(_settings.StorageDirectory,
                $"clip {clip.Type} sent: targets={report.Deliveries.Count} failed={failures.Length}"
                + string.Concat(failures.Select(failure => $" [{failure.DeviceName}: {failure.Outcome} {failure.Reason}]")));
        }
        catch (Exception exception) when (!cancellationToken.IsCancellationRequested)
        {
            SyncLog.Write(_settings.StorageDirectory, $"clip {clip.Type} send error: {exception.Message}");
            LastError = exception.Message;
        }
    }

    private void OnPropertyChanged([CallerMemberName] string? propertyName = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));

    private void QueueDevicesChanged()
    {
        // Progress comes in many small steps; one redraw covers everything since the last.
        if (Interlocked.Exchange(ref _devicesChangePending, 1) == 1) return;
        _dispatcher.BeginInvoke(() =>
        {
            Interlocked.Exchange(ref _devicesChangePending, 0);
            DevicesChanged?.Invoke(this, EventArgs.Empty);
        });
    }

    /// <summary>
    /// Applies the receive-folder preference to a finished file, then notifies. If the user has to be asked for
    /// the folder first, the file waits for the answer, with all that finish meanwhile.
    /// </summary>
    private async Task ProcessReceivedFileAsync(DeviceActivity received)
    {
        if (_settings.Current.ReceiveDestinationMode is ReceiveDestinationMode.Default or ReceiveDestinationMode.Folder)
        {
            _receivedFileNotifications.ShowReceivedFile(received.SavedPath!, received.DeviceName);
            return;
        }

        _awaitingFolder.Add(received);
        if (_isAskingForFolder) return;
        if (!_receiveBatch.TryGet(DateTimeOffset.UtcNow, out var folder))
        {
            _isAskingForFolder = true;
            try { folder = AskForFolder(); }
            finally { _isAskingForFolder = false; }
            // Timed from when the dialog closes, not from when it opened.
            _receiveBatch.Record(folder, DateTimeOffset.UtcNow);
        }

        var waiting = _awaitingFolder.ToArray();
        _awaitingFolder.Clear();
        foreach (var file in waiting)
        {
            var path = file.SavedPath!;
            if (folder is not null && await MoveReceivedFileAsync(path, folder) is { } destination)
            {
                path = destination;
                Devices.SetSavedPath(file.Id, path);
            }
            _receivedFileNotifications.ShowReceivedFile(path, file.DeviceName);
        }
    }

    /// <summary>Where the files that just arrived should go, or null when they stay where they are.</summary>
    private string? AskForFolder()
    {
        if (_settings.Current.ReceiveDestinationMode == ReceiveDestinationMode.Ask) return ChooseFolder();
        switch (AskForReceivePreference())
        {
            case MessageBoxResult.Yes:
                _settings.Update(current => current with { ReceiveDestinationMode = ReceiveDestinationMode.Default, ReceiveDestinationPath = null });
                return null;
            case MessageBoxResult.No:
                var folder = ChooseFolder();
                if (folder is not null)
                    _settings.Update(current => current with { ReceiveDestinationMode = ReceiveDestinationMode.Folder, ReceiveDestinationPath = folder });
                return folder;
            default:
                _settings.Update(current => current with { ReceiveDestinationMode = ReceiveDestinationMode.Ask, ReceiveDestinationPath = null });
                return ChooseFolder();
        }
    }

    /// <summary>Returns where the file went, or null when it stays where it is.</summary>
    private async Task<string?> MoveReceivedFileAsync(string path, string folder)
    {
        if (!File.Exists(path) || string.Equals(Path.GetDirectoryName(path), folder, StringComparison.OrdinalIgnoreCase)) return null;
        try
        {
            // To another drive, a large file takes a while.
            return await Task.Run(() =>
            {
                var destination = CollisionSafePath(folder, Path.GetFileName(path));
                File.Move(path, destination);
                return destination;
            });
        }
        catch (Exception exception)
        {
            LastError = $"Could not move received file: {exception.Message}";
            return null;
        }
    }

    private static string CollisionSafePath(string directory, string name)
    {
        var path = Path.Combine(directory, name);
        for (var number = 2; File.Exists(path); number++)
            path = Path.Combine(directory, $"{Path.GetFileNameWithoutExtension(name)} ({number}){Path.GetExtension(name)}");
        return path;
    }
}

public enum PasteMode
{
    KeepWindowOpen,
    CloseWindow,
}

public sealed record PasteRequest(ClipItem Clip, PasteMode Mode);
