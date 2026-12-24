using System.Text;
using ClipboardSS.Core.Models;
using ClipboardSS.Core.Storage;

namespace ClipboardSS.Core.Sync;

/// <summary>The local network as <see cref="DeviceManager"/> needs it.</summary>
public interface IDeviceNetwork
{
    /// <summary>What mDNS shows right now. Unauthenticated: it only nominates hosts to ping.</summary>
    IReadOnlyList<Peer> VisiblePeers { get; }
    /// <summary>One <c>/v1/ping</c> to one host; see <see cref="LivenessPing"/>.</summary>
    Task<PingOutcome> PingAsync(string host, Guid deviceId, byte[] pairKey, CancellationToken cancellationToken);
    /// <summary>Every host on the subnet that answers <c>/v1/id</c>. Unauthenticated, like mDNS.</summary>
    Task<IReadOnlyList<Peer>> SweepAsync(CancellationToken cancellationToken);
}

/// <summary>One paired device at one moment.</summary>
/// <param name="IsReachable">Files can be sent to it now.</param>
/// <param name="IsSyncPaused">Sync is paused for every device, whatever this one is set to.</param>
/// <param name="Transfers">Files on their way to or from it.</param>
public sealed record DeviceSnapshot(
    PairedDevice Device,
    DeviceStatus Status,
    bool IsReachable,
    bool IsSyncPaused,
    DateTimeOffset? ConnectedSince,
    DeviceTimes Times,
    IReadOnlyList<DeviceActivity> Transfers);

/// <summary>Everything the Devices window shows, at one moment.</summary>
/// <param name="Activity">Newest first, including what is still running.</param>
public sealed record DevicesSnapshot(
    DateTimeOffset At,
    bool IsSyncPaused,
    IReadOnlyList<DeviceSnapshot> Devices,
    IReadOnlyList<DeviceActivity> Activity);

/// <param name="Notice">What to tell the user, if anything is worth interrupting them for.</param>
public sealed record ClipSendReport(IReadOnlyList<ClipDelivery> Deliveries, string? Notice);

/// <summary>
/// The paired devices: which can be reached and which reach us, what is exchanged with them, pausing and
/// unpairing. Every member can be called from any thread.
/// </summary>
public sealed class DeviceManager : IDisposable
{
    public const string SyncPausedMessage = "Sync is paused. Resume it to send.";
    private static readonly TimeSpan CheckInterval = TimeSpan.FromSeconds(5);

    private readonly PairedDeviceStore _store;
    private readonly ClipSender _clipSender;
    private readonly FileSender _fileSender;
    private readonly FileReceiver _fileReceiver;
    private readonly IDeviceNetwork _network;
    private readonly string _activityPath;
    private readonly string _stagingDirectory;
    private readonly Func<DateTimeOffset> _clock;
    private readonly Timer _timer;
    private readonly CancellationTokenSource _lifetime = new();

    /// <summary>Guards everything below it. Never held while calling out: events, network, disk.</summary>
    private readonly object _gate = new();
    private readonly DeviceLinkTracker _links = new();
    private readonly DeviceActivityLog _activity = new();
    /// <summary>Devices that answered 426 or advertised an older version; a valid pong clears it.</summary>
    private readonly HashSet<Guid> _outdated = [];
    /// <summary>Devices whose last ping was refused as stale.</summary>
    private readonly HashSet<Guid> _clockSkewed = [];
    /// <summary>Devices that last answered that they have no pairing with this one.</summary>
    private readonly HashSet<Guid> _notPaired = [];
    /// <summary>Devices the user is waiting on after "Check again" or "Resume".</summary>
    private readonly HashSet<Guid> _checking = [];
    /// <summary>Devices being pinged back because they contacted us while we could not reach them.</summary>
    private readonly HashSet<Guid> _probing = [];
    /// <summary>Failed clip sends the user was told about, until one to that device goes through.</summary>
    private readonly Dictionary<Guid, ClipDeliveryOutcome> _reportedFailures = [];
    /// <summary>The hash of the clip each device was sent or sent us last. Forgotten when its status changes: until
    /// then it may have copied something we were not told about.</summary>
    private readonly Dictionary<Guid, string> _lastClips = [];
    /// <summary>Each device's status as last published, to notice when one changes.</summary>
    private Dictionary<Guid, DeviceStatus> _statuses = [];
    private readonly Dictionary<string, CancellationTokenSource> _sending = [];
    /// <summary>The last batch of files for each device; the next one waits for it.</summary>
    private readonly Dictionary<Guid, Task> _batches = [];
    private bool _started;
    private bool _paused;
    private bool _checkingAll;
    /// <summary>Bumped when sync is paused, so that a check still under way is ignored.</summary>
    private int _epoch;

    /// <summary>Held while saving, so that an older state never replaces a newer one. Taken before <see cref="_gate"/>.</summary>
    private readonly object _saveGate = new();

    /// <param name="stagingDirectory">Where folders are zipped before they are sent.</param>
    public DeviceManager(
        PairedDeviceStore store,
        ClipSender clipSender,
        FileSender fileSender,
        FileReceiver fileReceiver,
        IDeviceNetwork network,
        string activityPath,
        string stagingDirectory,
        Func<DateTimeOffset>? clock = null)
    {
        _store = store;
        _clipSender = clipSender;
        _fileSender = fileSender;
        _fileReceiver = fileReceiver;
        _network = network;
        _activityPath = activityPath;
        _stagingDirectory = stagingDirectory;
        _clock = clock ?? (() => DateTimeOffset.UtcNow);
        _timer = new Timer(_ => Tick(), null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
        LoadActivity();
        _fileReceiver.TransferChanged += ReceiverChanged;
    }

    /// <summary>Something in <see cref="Snapshot"/> changed. Raised on any thread; must not block.</summary>
    public event Action? Changed;
    /// <summary>A file from a paired device was saved. Raised on any thread; must not block.</summary>
    public event Action<DeviceActivity>? FileReceived;
    /// <summary>Something went wrong that belongs to no device's activity.</summary>
    public event Action<string>? Failed;

    public DevicesSnapshot Snapshot()
    {
        var devices = _store.Devices;
        var peers = _network.VisiblePeers;
        lock (_gate)
        {
            var now = _clock();
            _links.Refresh(now);
            return new DevicesSnapshot(
                now,
                _paused,
                devices.Select(device =>
                {
                    var status = StatusOf(device, peers, now);
                    return new DeviceSnapshot(
                        device,
                        status,
                        _links.IsReachable(device.Id) && status is not (DeviceStatus.Paused or DeviceStatus.NeedsUpdate),
                        _paused,
                        _links.ConnectedSince(device.Id),
                        _activity.TimesFor(device.Id),
                        _activity.Active.Where(entry => entry.DeviceId == device.Id).ToArray());
                }).ToArray(),
                _activity.Entries);
        }
    }

    public bool IsSyncPaused { get { lock (_gate) return _paused; } }

    /// <summary>Whether clips and files from this device are taken: not while it, or all of sync, is paused.</summary>
    public bool Accepts(Guid deviceId) => !IsSyncPaused && _store.IsConnected(deviceId);

    // Checking devices

    /// <summary>Starts checking every device every 5 seconds.</summary>
    public void Start()
    {
        lock (_gate)
        {
            _started = true;
            if (!_paused) _timer.Change(TimeSpan.Zero, CheckInterval);
        }
    }

    private void Tick()
    {
        _ = CheckAllAsync();
        // On its own: it waits while a large file that just arrived is being verified.
        _ = _fileReceiver.CleanupExpiredAsync();
    }

    /// <summary>Pauses everything: nothing is sent, and clips and files from other devices are refused.</summary>
    public async Task SetSyncPausedAsync(bool paused)
    {
        lock (_gate)
        {
            if (_paused == paused) return;
            _paused = paused;
            _epoch++;
            _checkingAll = false;
            _links.Reset();
            var running = _started && !paused;
            _timer.Change(running ? CheckInterval : Timeout.InfiniteTimeSpan, running ? CheckInterval : Timeout.InfiniteTimeSpan);
        }
        PublishStatuses(always: true);
        if (paused)
        {
            await EndTransfersAsync(null);
            SaveActivity();
        }
        else
        {
            await CheckAllAsync();
        }
    }

    /// <summary>
    /// Checks every paired device, all at once. A check that is still running when the next is due is left to finish.
    /// </summary>
    public async Task CheckAllAsync()
    {
        int epoch, check;
        IReadOnlyDictionary<Guid, string> recentHosts;
        lock (_gate)
        {
            if (_paused || _checkingAll || _lifetime.IsCancellationRequested) return;
            _checkingAll = true;
            epoch = _epoch;
            check = _links.BeginCheck();
            recentHosts = _links.RecentHosts(_clock());
        }
        try
        {
            var devices = _store.Devices;
            var report = await DeviceLiveness.ResolveAsync(
                devices, _network.VisiblePeers, PingAsync, _lifetime.Token, recentHosts).ConfigureAwait(false);
            Apply(report, devices, check, epoch, definite: false);
        }
        catch (OperationCanceledException) when (_lifetime.IsCancellationRequested)
        {
        }
        finally
        {
            lock (_gate)
                if (epoch == _epoch) _checkingAll = false;
        }
    }

    /// <summary>
    /// Looks for a device now, everywhere it might be. Its status is <see cref="DeviceStatus.Checking"/>
    /// meanwhile, and the outcome is its new status.
    /// </summary>
    public async Task<bool> CheckDeviceAsync(Guid deviceId)
    {
        if (Find(deviceId) is not { Connected: true } device || IsSyncPaused) return false;
        lock (_gate)
            if (!_checking.Add(deviceId)) return _links.IsReachable(deviceId);
        PublishStatuses();
        try
        {
            return await LocateAsync(device, _lifetime.Token).ConfigureAwait(false) is not null;
        }
        catch (OperationCanceledException)
        {
            return false;
        }
        finally
        {
            lock (_gate) _checking.Remove(deviceId);
            PublishStatuses();
        }
    }

    /// <summary>
    /// Pings a device at the addresses known for it and, failing that, at every host on the subnet that claims
    /// its id. Only a valid pong makes it reachable or moves its stored host. Returns where it answered.
    /// </summary>
    private async Task<Peer?> LocateAsync(PairedDevice device, CancellationToken cancellationToken)
    {
        int epoch, check;
        string? recentHost;
        lock (_gate)
        {
            epoch = _epoch;
            check = _links.BeginCheck();
            recentHost = _links.RecentHosts(_clock()).GetValueOrDefault(device.Id);
        }
        var hosts = DeviceLiveness.CandidateHosts(device, _network.VisiblePeers, recentHost);
        var report = await DeviceLiveness.VerifyAsync(device, hosts, PingAsync, cancellationToken).ConfigureAwait(false);
        if (!report.VerifiedHosts.ContainsKey(device.Id))
        {
            var claimed = (await _network.SweepAsync(cancellationToken).ConfigureAwait(false))
                .Where(peer => peer.Id == device.Id).ToArray();
            // Also at an address tried before: it has just answered there, so only that ping was lost.
            report.Merge(await DeviceLiveness.VerifyAsync(
                device, claimed.Select(peer => peer.Host), PingAsync, cancellationToken).ConfigureAwait(false));
            // A v1 peer cannot answer a ping; its advertised version is the only signal.
            if (!report.VerifiedHosts.ContainsKey(device.Id) && claimed.Any(peer => peer.NeedsUpdate))
                report.UpgradeRequired.Add(device.Id);
        }
        Apply(report, [device], check, epoch, definite: true);
        return report.VerifiedHosts.TryGetValue(device.Id, out var host)
            ? new Peer(device.Id, device.Name, host, 51888)
            : null;
    }

    private Task<PingOutcome> PingAsync(PairedDevice device, string host, CancellationToken cancellationToken)
    {
        byte[]? key;
        // A key that cannot be read is no evidence about this device; the others proceed.
        try { key = _store.GetKey(device.Id); }
        catch (Exception) { return Task.FromResult(PingOutcome.Unverified); }
        return key is null
            ? Task.FromResult(PingOutcome.Unverified)
            : _network.PingAsync(host, device.Id, key, cancellationToken);
    }

    /// <summary>
    /// The only place where a device becomes reachable, has its stored host moved, or is marked outdated, and
    /// only from ping results. With <paramref name="definite"/>, a device that did not answer is unreachable at once.
    /// </summary>
    private void Apply(LivenessReport report, IReadOnlyCollection<PairedDevice> devices, int check, int epoch, bool definite)
    {
        lock (_gate)
            if (epoch != _epoch) return;
        var moved = DeviceLiveness.HostUpdates(devices, report);
        if (DeviceLiveness.StoreHostUpdates(moved, _store.UpdateHost) is { } error)
            Failed?.Invoke($"Could not save the device address: {error}");

        // One of them may have been unpaired while it was being checked.
        var paired = _store.Devices.Select(device => device.Id).ToHashSet();
        bool lostOne;
        lock (_gate)
        {
            if (epoch != _epoch) return;
            var now = _clock();
            var before = _links.ReachableIds;
            foreach (var id in devices.Select(device => device.Id).Where(paired.Contains))
            {
                var answered = report.VerifiedHosts.ContainsKey(id);
                _links.NoteCheck(id, check, answered, now, definite);
                if (answered) _activity.NoteSeen(id, now);
                if (_links.IsReachable(id))
                {
                    _outdated.Remove(id);
                    _clockSkewed.Remove(id);
                    _notPaired.Remove(id);
                    continue;
                }
                if (report.UpgradeRequired.Contains(id)) _outdated.Add(id);
                if (report.ClockSkew.Contains(id)) _clockSkewed.Add(id);
                else _clockSkewed.Remove(id);
                if (report.NotPaired.Contains(id)) _notPaired.Add(id);
                else _notPaired.Remove(id);
            }
            lostOne = before.Except(_links.ReachableIds).Any();
        }
        // So that "last seen" survives a restart.
        if (lostOne) SaveActivity();
        PublishStatuses(always: moved.Count > 0);
    }

    /// <summary>
    /// A paired device proved itself with a request from <paramref name="remoteHost"/>. If we cannot reach it
    /// right now, ping it back there at once: its address may have changed since the one we stored.
    /// </summary>
    public void NoteContact(Guid deviceId, string remoteHost)
    {
        var now = _clock();
        // First: right after pairing it may be faster than our own list of devices.
        lock (_gate) _links.NoteContact(deviceId, remoteHost, now);
        if (Find(deviceId) is not { } device) return;
        var probe = false;
        int epoch, check = 0;
        string? recentHost = null;
        lock (_gate)
        {
            _activity.NoteSeen(deviceId, now);
            epoch = _epoch;
            if (!_paused && !_links.IsReachable(deviceId) && _probing.Add(deviceId))
            {
                probe = true;
                check = _links.BeginCheck();
                recentHost = _links.RecentHosts(now).GetValueOrDefault(deviceId);
            }
        }
        PublishStatuses();
        if (probe) _ = ProbeBackAsync(device, recentHost, check, epoch);
    }

    private async Task ProbeBackAsync(PairedDevice device, string? recentHost, int check, int epoch)
    {
        try
        {
            var report = await DeviceLiveness.VerifyAsync(
                device,
                DeviceLiveness.CandidateHosts(device, _network.VisiblePeers, recentHost),
                PingAsync,
                _lifetime.Token).ConfigureAwait(false);
            // Only a pong changes anything; a miss leaves the regular check in charge.
            if (report.VerifiedHosts.Count > 0) Apply(report, [device], check, epoch, definite: false);
        }
        catch (OperationCanceledException)
        {
        }
        finally
        {
            lock (_gate) _probing.Remove(device.Id);
        }
    }

    // Changing devices

    /// <summary>A device was just paired: what was known about it came from an earlier pairing.</summary>
    public async Task NotePairedAsync(Guid deviceId)
    {
        lock (_gate)
        {
            _links.ForgetCheck(deviceId);
            _outdated.Remove(deviceId);
            _clockSkewed.Remove(deviceId);
            _notPaired.Remove(deviceId);
            _reportedFailures.Remove(deviceId);
        }
        PublishStatuses(always: true);
        await CheckDeviceAsync(deviceId).ConfigureAwait(false);
    }

    /// <summary>Pauses or resumes one device: while paused, nothing is exchanged with it.</summary>
    public async Task SetDevicePausedAsync(Guid deviceId, bool paused)
    {
        _store.SetConnected(deviceId, !paused);
        PublishStatuses();
        if (paused) await EndTransfersAsync(deviceId).ConfigureAwait(false);
        else await CheckDeviceAsync(deviceId).ConfigureAwait(false);
    }

    /// <summary>Removes a pairing and everything remembered about the device.</summary>
    public async Task UnpairAsync(Guid deviceId)
    {
        await EndTransfersAsync(deviceId).ConfigureAwait(false);
        _store.RemoveDevice(deviceId);
        var paired = _store.Devices.Select(device => device.Id).ToHashSet();
        lock (_gate)
        {
            _links.Retain(paired);
            _activity.Retain(paired);
            _outdated.IntersectWith(paired);
            _clockSkewed.IntersectWith(paired);
            _notPaired.IntersectWith(paired);
            _reportedFailures.Remove(deviceId);
            _lastClips.Remove(deviceId);
            _batches.Remove(deviceId);
        }
        SaveActivity();
        PublishStatuses(always: true);
    }

    // Clips

    /// <summary>
    /// Sends a copy to every device that is not paused and does not have it already: Windows reports the same copy
    /// again as it is pasted, or as the app it was made in quits. A device that is simply off is no news: it is
    /// neither listed nor reported for every copy. Any other failure is reported once until a send gets through.
    /// Each result is listed as soon as it is known.
    /// </summary>
    /// <param name="onNews">
    /// Gets what the user has to be told so far, whenever that grows. Called on any thread, one call at a time.
    /// </param>
    public async Task<ClipSendReport> SendClipAsync(
        ClipItem clip,
        CancellationToken cancellationToken = default,
        Action<string>? onNews = null)
    {
        var devices = _store.Devices;
        var peers = _network.VisiblePeers;
        IReadOnlyList<Peer> targets;
        DateTimeOffset startedAt;
        lock (_gate)
        {
            if (_paused) return new([], null);
            startedAt = _clock();
            targets = DeviceLiveness.SendTargets(devices, peers, _outdated, _links.ReachableIds)
                .Where(target => _lastClips.GetValueOrDefault(target.Id) != clip.ContentHash)
                .ToArray();
            foreach (var target in targets) _lastClips[target.Id] = clip.ContentHash;
        }
        var undelivered = targets.Select(target => target.Id).ToHashSet();
        var news = new List<ClipDelivery>();
        void Ended(ClipDelivery delivery)
        {
            if (delivery.Outcome == ClipDeliveryOutcome.Delivered) undelivered.Remove(delivery.DeviceId);
            else ForgetLastClip(delivery.DeviceId, clip);
            if (!NoteDelivery(delivery, clip.Type, startedAt)) return;
            news.Add(delivery);
            onNews?.Invoke(ClipDelivery.Message(news));
        }
        try
        {
            // Off the caller's thread: encoding and sealing an image takes a while.
            var deliveries = await Task.Run(
                () => _clipSender.BroadcastAsync(clip, targets, cancellationToken, Ended), cancellationToken).ConfigureAwait(false);
            return new(deliveries, news.Count == 0 ? null : ClipDelivery.Message(news));
        }
        finally
        {
            // Also those without a result, when the send was cancelled or could not start.
            foreach (var id in undelivered) ForgetLastClip(id, clip);
        }
    }

    /// <summary>Copying the same again tries again where it did not arrive.</summary>
    private void ForgetLastClip(Guid deviceId, ClipItem clip)
    {
        lock (_gate)
            if (_lastClips.GetValueOrDefault(deviceId) == clip.ContentHash) _lastClips.Remove(deviceId);
    }

    /// <summary>Records how sending a clip to one device ended.</summary>
    /// <returns>Whether it is a failure that the user has not been told about yet.</returns>
    private bool NoteDelivery(ClipDelivery delivery, ClipType type, DateTimeOffset startedAt)
    {
        var id = delivery.DeviceId;
        var isNews = false;
        lock (_gate)
        {
            // Unpaired meanwhile: nothing is remembered about it any more.
            if (Find(id) is null) return false;
            var finishedAt = _clock();
            _links.Refresh(finishedAt);
            if (delivery.Outcome == ClipDeliveryOutcome.Delivered) _reportedFailures.Remove(id);
            else if (delivery.Outcome == ClipDeliveryOutcome.Unreachable && !_links.IsReachable(id) && !_links.IsHeard(id)) return false;
            else if (!_reportedFailures.TryGetValue(id, out var reported) || reported != delivery.Outcome)
            {
                _reportedFailures[id] = delivery.Outcome;
                isNews = true;
            }
            _activity.Add(ClipEntry(type, id, delivery.DeviceName, ActivityDirection.Sent, startedAt) with
            {
                FinishedAt = finishedAt,
                Status = delivery.Outcome == ClipDeliveryOutcome.Delivered ? ActivityStatus.Done : ActivityStatus.Failed,
                Detail = delivery.Outcome.FailureMessage(),
            });
        }
        SaveActivity();
        Changed?.Invoke();
        return isNews;
    }

    /// <summary>A clip from a paired device was taken.</summary>
    public void NoteClipReceived(ClipPayload payload, Guid sourceDeviceId)
    {
        if (Find(sourceDeviceId) is not { } device) return;
        lock (_gate)
        {
            _lastClips[device.Id] = payload.ContentHash;
            var now = _clock();
            _activity.Add(ClipEntry(payload.Type, device.Id, device.Name, ActivityDirection.Received, now) with
            {
                FinishedAt = now,
                Status = ActivityStatus.Done,
            });
        }
        SaveActivity();
        Changed?.Invoke();
    }

    private static DeviceActivity ClipEntry(
        ClipType type, Guid deviceId, string deviceName, ActivityDirection direction, DateTimeOffset startedAt) =>
        new(NewId(), deviceId, deviceName, direction, type == ClipType.Image ? ActivityKind.Image : ActivityKind.Text, startedAt)
        {
            Progress = 1,
        };

    // Files

    /// <summary>
    /// Sends files and folders to one device, one after another and after any batch already on its way to it.
    /// Returns null when all of them went through, or why the last one that failed did not.
    /// </summary>
    public Task<string?> SendFilesAsync(IReadOnlyCollection<string> paths, Guid deviceId)
    {
        lock (_gate)
        {
            // Off the caller's thread, which may be the one that draws the window.
            var batch = _batches.GetValueOrDefault(deviceId, Task.CompletedTask).ContinueWith(async _ =>
            {
                string? failure = null;
                foreach (var path in paths) failure = await SendFileAsync(path, deviceId).ConfigureAwait(false) ?? failure;
                return failure;
            }, CancellationToken.None, TaskContinuationOptions.None, TaskScheduler.Default).Unwrap();
            _batches[deviceId] = batch;
            return batch;
        }
    }

    /// <summary>
    /// Sends one file, or a folder as a .zip, and follows it in the activity. Returns null when it went
    /// through, or why it did not.
    /// </summary>
    public async Task<string?> SendFileAsync(string path, Guid deviceId)
    {
        if (Find(deviceId) is not { } device) return "That device is no longer paired.";
        var isFolder = Directory.Exists(path);
        var name = Path.GetFileName(Path.TrimEndingDirectorySeparator(path));
        var id = NewId();
        using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(_lifetime.Token);
        // Listed before the device is checked and the file hashed: both take a while.
        lock (_gate)
        {
            _sending[id] = cancellation;
            _activity.Add(new DeviceActivity(id, device.Id, device.Name, ActivityDirection.Sent, ActivityKind.File, _clock())
            {
                FileName = SafeName.File(isFolder ? $"{name}.zip" : name),
                ByteCount = isFolder ? null : FileSize(path),
            });
        }
        Changed?.Invoke();

        string? staging = null;
        try
        {
            if (IsSyncPaused) throw new FileSendException(SyncPausedMessage);
            if (!device.Connected) throw new FileSendException($"{device.Name} is paused. Resume it to send.");
            var peer = await LocateAsync(device, cancellation.Token).ConfigureAwait(false)
                ?? throw new FileSendException(UnreachableMessage(device));
            if (isFolder)
            {
                staging = Path.Combine(_stagingDirectory, id);
                path = await ZipAsync(path, staging, cancellation.Token).ConfigureAwait(false);
                UpdateTransfer(id, entry => entry with { ByteCount = FileSize(path) });
            }
            var outcome = await _fileSender.SendAsync(
                path, peer, new ProgressSink(progress => ShowProgress(id, progress)), cancellation.Token, id).ConfigureAwait(false);
            if (outcome == FileSendOutcome.Delivered) FinishTransfer(id, ActivityStatus.Done);
            else FinishTransfer(id, ActivityStatus.Unconfirmed, DeviceActivity.UnconfirmedMessage);
            return null;
        }
        catch (FileSendCancelledByReceiverException exception)
        {
            FinishTransfer(id, ActivityStatus.Cancelled, exception.Message);
            return exception.Message;
        }
        // Once cancelled here, it does not matter what else went wrong.
        catch (Exception) when (cancellation.IsCancellationRequested)
        {
            FinishTransfer(id, ActivityStatus.Cancelled);
            return "The transfer was cancelled.";
        }
        catch (Exception exception)
        {
            var reason = FileTransferFailure.Sending(exception, device.Name);
            FinishTransfer(id, ActivityStatus.Failed, reason);
            return reason;
        }
        finally
        {
            lock (_gate) _sending.Remove(id);
            if (staging is not null) DeleteFolder(staging);
        }
    }

    /// <summary>Stops a transfer in either direction.</summary>
    public async Task CancelTransferAsync(string id)
    {
        CancelSends(entry => entry.Id == id);
        await _fileReceiver.StopReceivingAsync(transferId: id).ConfigureAwait(false);
    }

    /// <summary>Empties the list of what was exchanged; what is still running stays, and so do the last times.</summary>
    public void ClearActivity()
    {
        lock (_gate) _activity.ClearFinished();
        SaveActivity();
        Changed?.Invoke();
    }

    /// <summary>A received file was moved to where the user wants it.</summary>
    public void SetSavedPath(string id, string path)
    {
        lock (_gate) _activity.SetSavedPath(id, path);
        SaveActivity();
        Changed?.Invoke();
    }

    public void Dispose()
    {
        _fileReceiver.TransferChanged -= ReceiverChanged;
        _timer.Dispose();
        _lifetime.Cancel();
        SaveActivity();
    }

    /// <summary>Stops the transfers under way: all of them, or those with one device.</summary>
    private async Task EndTransfersAsync(Guid? deviceId)
    {
        CancelSends(entry => deviceId is null || entry.DeviceId == deviceId);
        await _fileReceiver.StopReceivingAsync(deviceId).ConfigureAwait(false);
    }

    private void CancelSends(Func<DeviceActivity, bool> which)
    {
        lock (_gate)
        {
            foreach (var entry in _activity.Active.Where(which))
                // Its callbacks run elsewhere: they must not run inside this lock.
                if (_sending.TryGetValue(entry.Id, out var cancellation)) _ = cancellation.CancelAsync();
        }
    }

    private void ReceiverChanged(FileTransferProgress progress)
    {
        var id = progress.TransferId;
        switch (progress.Status)
        {
            // The offer itself. Later progress must not bring back an entry the user has cleared.
            case FileTransferStatus.Active when progress.BytesTransferred == 0:
                if (Find(progress.DeviceId) is not { } device) return;
                lock (_gate)
                {
                    _activity.Add(new DeviceActivity(
                        id, device.Id, device.Name, ActivityDirection.Received, ActivityKind.File, _clock())
                    {
                        FileName = progress.FileName,
                        ByteCount = progress.TotalBytes,
                    });
                }
                Changed?.Invoke();
                break;
            case FileTransferStatus.Active:
                ShowProgress(id, progress);
                break;
            case FileTransferStatus.Completed:
                if (FinishTransfer(id, ActivityStatus.Done, savedPath: progress.SavedPath) is { } entry) FileReceived?.Invoke(entry);
                break;
            case FileTransferStatus.Cancelled:
                FinishTransfer(id, ActivityStatus.Cancelled);
                break;
            default:
                FinishTransfer(id, ActivityStatus.Failed, FileTransferFailure.Receiving(progress.Error));
                break;
        }
    }

    private void ShowProgress(string id, FileTransferProgress progress)
    {
        if (progress.Status == FileTransferStatus.Active && progress.TotalBytes > 0)
            UpdateTransfer(id, entry => entry with { Progress = (double)progress.BytesTransferred / progress.TotalBytes });
    }

    private void UpdateTransfer(string id, Func<DeviceActivity, DeviceActivity> change)
    {
        lock (_gate)
            if (!_activity.Update(id, change)) return;
        Changed?.Invoke();
    }

    /// <summary>Returns the finished entry, or null when there is no such transfer under way.</summary>
    private DeviceActivity? FinishTransfer(string id, ActivityStatus status, string? detail = null, string? savedPath = null)
    {
        DeviceActivity? finished;
        lock (_gate)
        {
            var finishedAt = _clock();
            if (!_activity.Update(id, entry => entry with
                {
                    Status = status,
                    FinishedAt = finishedAt,
                    Progress = status == ActivityStatus.Done ? 1 : entry.Progress,
                    Detail = detail,
                    SavedPath = savedPath,
                })) return null;
            finished = _activity.Find(id);
        }
        SaveActivity();
        Changed?.Invoke();
        return finished;
    }

    // Shared

    private PairedDevice? Find(Guid deviceId) => _store.Devices.FirstOrDefault(device => device.Id == deviceId);

    /// <summary>Call under <see cref="_gate"/>.</summary>
    private DeviceStatus StatusOf(PairedDevice device, IReadOnlyList<Peer> peers, DateTimeOffset now) => DeviceStatuses.Resolve(
        paused: _paused || !device.Connected,
        needsUpdate: DeviceLiveness.NeedsUpdate(device.Id, peers, _outdated, _links.ReachableIds),
        clockOutOfSync: _clockSkewed.Contains(device.Id),
        reachable: _links.IsReachable(device.Id),
        heard: _links.IsHeard(device.Id),
        checking: _checking.Contains(device.Id) || _links.IsSettling(device.Id, now),
        notPaired: _notPaired.Contains(device.Id));

    /// <summary>Raises <see cref="Changed"/> when a device's status is not what it last was.</summary>
    private void PublishStatuses(bool always = false)
    {
        var devices = _store.Devices;
        var peers = _network.VisiblePeers;
        lock (_gate)
        {
            var now = _clock();
            _links.Refresh(now);
            var next = devices.ToDictionary(device => device.Id, device => StatusOf(device, peers, now));
            var changed = next.Where(pair => !_statuses.TryGetValue(pair.Key, out var status) || status != pair.Value)
                .Select(pair => pair.Key).ToArray();
            foreach (var id in changed) _lastClips.Remove(id);
            var same = changed.Length == 0 && next.Count == _statuses.Count;
            _statuses = next;
            if (same && !always) return;
        }
        Changed?.Invoke();
    }

    private string UnreachableMessage(PairedDevice device)
    {
        var peers = _network.VisiblePeers;
        lock (_gate)
        {
            if (DeviceLiveness.NeedsUpdate(device.Id, peers, _outdated, _links.ReachableIds)) return WireProtocol.UpdateOtherDeviceMessage;
            if (_clockSkewed.Contains(device.Id)) return WireProtocol.ClockOutOfSyncMessage([device.Name]);
            if (_notPaired.Contains(device.Id)) return DeviceStatus.NeedsPairing.Advice(device.Name)!;
        }
        return $"Could not reach {device.Name}. Open ClipboardSS on it, on the same Wi-Fi.";
    }

    private void LoadActivity()
    {
        try
        {
            if (File.Exists(_activityPath)) _activity.Restore(File.ReadAllText(_activityPath), _clock());
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
        {
            // Only history: start with an empty list.
        }
        _activity.Retain(_store.Devices.Select(device => device.Id).ToHashSet());
    }

    private void SaveActivity()
    {
        lock (_saveGate)
        {
            string json;
            lock (_gate) json = _activity.ToJson();
            try { AtomicFile.WriteAllBytes(_activityPath, Encoding.UTF8.GetBytes(json)); }
            catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
            {
                // Only history: the next save may work.
            }
        }
    }

    private static async Task<string> ZipAsync(string folder, string destination, CancellationToken cancellationToken)
    {
        try { return await Task.Run(() => FolderArchiver.Zip(folder, destination, cancellationToken), cancellationToken).ConfigureAwait(false); }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
        {
            throw new FileSendException("The folder could not be read.");
        }
    }

    private static void DeleteFolder(string path)
    {
        try { Directory.Delete(path, recursive: true); }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { }
    }

    private static long? FileSize(string path)
    {
        try { return new FileInfo(path) is { Exists: true } info ? info.Length : null; }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or ArgumentException) { return null; }
    }

    private static string NewId() => Guid.NewGuid().ToString("D");

    /// <summary>Reports on the thread that made the progress; <see cref="Progress{T}"/> would let reports overtake each other.</summary>
    private sealed class ProgressSink(Action<FileTransferProgress> report) : IProgress<FileTransferProgress>
    {
        public void Report(FileTransferProgress value) => report(value);
    }
}
