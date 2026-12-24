using System.IO.Compression;
using ClipboardSS.Core.Models;
using ClipboardSS.Core.Protocol;
using ClipboardSS.Core.Storage;
using ClipboardSS.Core.Sync;

namespace ClipboardSS.Core.Tests;

/// <summary>Two real device managers, "PC" and "Phone", on an in-memory network. Mirrors app_state_devices_test.dart.</summary>
public sealed class DeviceManagerTests : IDisposable
{
    private readonly Lan _lan = new();
    private readonly App _pc;
    private readonly App _phone;

    public DeviceManagerTests()
    {
        _pc = new App(_lan, "10.0.0.1", "PC");
        _phone = new App(_lan, "10.0.0.2", "Phone");
    }

    public void Dispose()
    {
        _pc.Dispose();
        _phone.Dispose();
        _lan.Dispose();
    }

    private void Wait(int seconds) => _lan.Now += TimeSpan.FromSeconds(seconds);
    private DeviceSnapshot PhoneOnPc => Assert.Single(_pc.Manager.Snapshot().Devices);
    private DeviceSnapshot PcOnPhone => Assert.Single(_phone.Manager.Snapshot().Devices);
    private DeviceActivity PcEntry => _pc.Manager.Snapshot().Activity[0];
    private static CancellationToken Token => TestContext.Current.CancellationToken;

    /// <summary>What pairing leaves behind on both sides, after the check it triggers.</summary>
    private async Task PairAsync()
    {
        var key = Enumerable.Repeat((byte)5, 32).ToArray();
        _pc.Store.AddDevice(new PairedDevice(_phone.Identity.Id, "Phone", _phone.Host), key);
        _phone.Store.AddDevice(new PairedDevice(_pc.Identity.Id, "PC", _pc.Host), key);
        await _pc.Manager.NotePairedAsync(_phone.Identity.Id);
        await _phone.Manager.NotePairedAsync(_pc.Identity.Id);
        await _lan.SettleAsync();
    }

    private ClipItem Clip(string text) => new ClipStore(Path.Combine(_lan.Directory, Guid.NewGuid().ToString("N"))).AddText(text);

    private string NewFile(string name, int size = 3)
    {
        var path = Path.Combine(_lan.Directory, name);
        File.WriteAllBytes(path, Enumerable.Repeat((byte)7, size).ToArray());
        return path;
    }

    [Fact]
    public async Task TwoDevicesAreShownConnectedRightAfterPairingAndSinceWhen()
    {
        await PairAsync();
        Assert.Equal(DeviceStatus.Connected, PhoneOnPc.Status);
        Assert.Equal(DeviceStatus.Connected, PcOnPhone.Status);
        Assert.Equal(_lan.Now, PhoneOnPc.ConnectedSince);
        Assert.True(PhoneOnPc.IsReachable);
    }

    [Fact]
    public async Task ADeviceThatChecksInWhileItsPairingIsStillBeingSavedIsNotOverlooked()
    {
        var key = Enumerable.Repeat((byte)5, 32).ToArray();
        _phone.Store.AddDevice(new PairedDevice(_pc.Identity.Id, "PC", _pc.Host), key);
        // The phone was faster: it has pinged the PC, and does not do so again at once.
        _pc.Manager.NoteContact(_phone.Identity.Id, _phone.Host);
        _lan.SwitchedOff.Add(_pc.Host);
        _pc.Store.AddDevice(new PairedDevice(_phone.Identity.Id, "Phone", _phone.Host), key);
        await _pc.Manager.NotePairedAsync(_phone.Identity.Id);
        Assert.Equal(DeviceStatus.Connected, PhoneOnPc.Status);
    }

    [Fact]
    public async Task ADeviceThatIsSwitchedOffGoesOfflineAfterTwoMissedChecks()
    {
        await PairAsync();
        _lan.SwitchedOff.Add(_phone.Host);
        Wait(5);
        await _pc.Manager.CheckAllAsync();
        Assert.Equal(DeviceStatus.Connected, PhoneOnPc.Status);

        Wait(15);
        await _pc.Manager.CheckAllAsync();
        Assert.Equal(DeviceStatus.Offline, PhoneOnPc.Status);
        Assert.Null(PhoneOnPc.ConnectedSince);
        Assert.Equal(_lan.Now.AddSeconds(-20), PhoneOnPc.Times.LastSeenAt);
    }

    [Fact]
    public async Task ALinkThatWorksOneWayOnlySaysWhichWay()
    {
        await PairAsync();
        // The phone stops answering but still reaches the PC, like behind a firewall.
        _lan.SwitchedOff.Add(_phone.Host);
        for (var check = 0; check < 2; check++)
        {
            Wait(5);
            await _pc.Manager.CheckAllAsync();
            await _phone.Manager.CheckAllAsync();
        }
        Assert.Equal(DeviceStatus.ReceiveOnly, PhoneOnPc.Status);
        Assert.False(PhoneOnPc.IsReachable);
    }

    [Fact]
    public async Task ADeviceThatContactsUsFromANewAddressIsReachableThereAtOnce()
    {
        await PairAsync();
        _lan.Move(_phone, "10.0.0.77");
        for (var check = 0; check < 2; check++)
        {
            Wait(8);
            await _pc.Manager.CheckAllAsync();
        }
        Assert.Equal(DeviceStatus.Offline, PhoneOnPc.Status);

        await _phone.Manager.CheckAllAsync();
        await _pc.Eventually(() => PhoneOnPc.Status == DeviceStatus.Connected);
        Assert.Equal("10.0.0.77", PhoneOnPc.Device.Host);
    }

    [Fact]
    public async Task CheckingADeviceByHandAlsoLooksForItOnTheWholeSubnet()
    {
        await PairAsync();
        _lan.Move(_phone, "10.0.0.77");
        var statuses = new List<DeviceStatus>();
        _pc.Manager.Changed += () => statuses.Add(PhoneOnPc.Status);
        Wait(20);

        Assert.True(await _pc.Manager.CheckDeviceAsync(_phone.Identity.Id));
        Assert.Equal("10.0.0.77", PhoneOnPc.Device.Host);
        Assert.Equal(DeviceStatus.Checking, statuses[0]);

        _lan.SwitchedOff.Add("10.0.0.77");
        Assert.False(await _pc.Manager.CheckDeviceAsync(_phone.Identity.Id));
        Assert.Equal(DeviceStatus.Offline, PhoneOnPc.Status);
    }

    [Fact]
    public async Task ADeviceOnAnOlderVersionOrWithAWrongClockSaysSo()
    {
        await PairAsync();
        _lan.Answer = _ => new HttpResponse(426, new Dictionary<string, string>(), []);
        await _pc.Manager.CheckDeviceAsync(_phone.Identity.Id);
        Assert.Equal(DeviceStatus.NeedsUpdate, PhoneOnPc.Status);

        _lan.Answer = _ => new HttpResponse(400, new Dictionary<string, string>(), "{\"status\":\"stale\"}"u8.ToArray());
        await _pc.Manager.CheckDeviceAsync(_phone.Identity.Id);
        Assert.Equal(
            "Update ClipboardSS on the other device to keep syncing.",
            await _pc.Manager.SendFileAsync(NewFile("a.txt"), _phone.Identity.Id));

        _lan.Answer = null;
        await _pc.Manager.CheckDeviceAsync(_phone.Identity.Id);
        Assert.Equal(DeviceStatus.Connected, PhoneOnPc.Status);
        _lan.Answer = _ => new HttpResponse(400, new Dictionary<string, string>(), "{\"status\":\"stale\"}"u8.ToArray());
        await _pc.Manager.CheckDeviceAsync(_phone.Identity.Id);
        Assert.Equal(DeviceStatus.ClockOutOfSync, PhoneOnPc.Status);
    }

    [Fact]
    public async Task ADeviceThatWasUnpairedOnTheOtherSideSaysSo()
    {
        await PairAsync();
        await _phone.Manager.UnpairAsync(_pc.Identity.Id);
        for (var check = 0; check < 2; check++)
        {
            Wait(8);
            await _pc.Manager.CheckAllAsync();
        }
        Assert.Equal(DeviceStatus.NeedsPairing, PhoneOnPc.Status);
        Assert.False(PhoneOnPc.IsReachable);
        Assert.Equal(
            "Phone is no longer paired with this device. Unpair it here, then pair them again.",
            await _pc.Manager.SendFileAsync(NewFile("a.txt"), _phone.Identity.Id));

        // Another device now has the phone's address: it does not know the PC, but it is not the phone.
        _lan.Move(_phone, "10.0.0.77");
        _lan.SwitchedOff.Add("10.0.0.77");
        using var tablet = new App(_lan, "10.0.0.2", "Tablet");
        await _pc.Manager.CheckAllAsync();
        Assert.Equal(DeviceStatus.Offline, PhoneOnPc.Status);

        _lan.SwitchedOff.Clear();
        await PairAsync();
        Assert.Equal(DeviceStatus.Connected, PhoneOnPc.Status);
    }

    [Fact]
    public async Task AClipIsListedOnBothSidesWithTheDeviceAndTheTime()
    {
        await PairAsync();
        var report = await _pc.Manager.SendClipAsync(Clip("secret text"), Token);
        Assert.Equal(ClipDeliveryOutcome.Delivered, Assert.Single(report.Deliveries).Outcome);
        Assert.Null(report.Notice);

        var sent = Assert.Single(_pc.Manager.Snapshot().Activity);
        Assert.Equal(("Text", "Phone", true, ActivityStatus.Done), (sent.Title, sent.DeviceName, sent.IsSent, sent.Status));
        var received = Assert.Single(_phone.Manager.Snapshot().Activity);
        Assert.Equal(("PC", false), (received.DeviceName, received.IsSent));
        Assert.Equal(_lan.Now, PhoneOnPc.Times.LastSentAt);
        Assert.Equal(_lan.Now, PcOnPhone.Times.LastReceivedAt);
        // The list says that something was sent, never what.
        Assert.DoesNotContain("secret", File.ReadAllText(_pc.ActivityPath));
    }

    [Fact]
    public async Task ADeviceThatIsOffIsNotAFailureForEveryCopy()
    {
        await PairAsync();
        _lan.SwitchedOff.Add(_phone.Host);
        // It was there a moment ago: worth knowing that this copy did not arrive.
        var first = await _pc.Manager.SendClipAsync(Clip("one"), Token);
        Assert.Equal("Not sent to Phone. It could not be reached.", first.Notice);
        Assert.Equal(ActivityStatus.Failed, PcEntry.Status);
        Assert.Equal(_lan.Now, PhoneOnPc.Times.LastFailedAt);

        // Said once, not for every copy.
        Assert.Null((await _pc.Manager.SendClipAsync(Clip("two"), Token)).Notice);

        Wait(20);
        await _pc.Manager.CheckAllAsync();
        await _pc.Manager.CheckAllAsync();
        Assert.Equal(DeviceStatus.Offline, PhoneOnPc.Status);
        var listed = _pc.Manager.Snapshot().Activity.Count;
        Assert.Null((await _pc.Manager.SendClipAsync(Clip("three"), Token)).Notice);
        Assert.Equal(listed, _pc.Manager.Snapshot().Activity.Count);

        // After a send that went through, a new failure is news again.
        _lan.SwitchedOff.Clear();
        await _pc.Manager.CheckAllAsync();
        Assert.Null((await _pc.Manager.SendClipAsync(Clip("four"), Token)).Notice);
        _lan.SwitchedOff.Add(_phone.Host);
        Assert.NotNull((await _pc.Manager.SendClipAsync(Clip("five"), Token)).Notice);
    }

    [Fact]
    public async Task ADeviceIsNotSentWhatItAlreadyHas()
    {
        await PairAsync();
        await _pc.Manager.SendClipAsync(Clip("one"), Token);
        // Windows reports the same copy again as it is pasted, or as its app quits.
        Assert.Empty((await _pc.Manager.SendClipAsync(Clip("one"), Token)).Deliveries);
        await _phone.Manager.SendClipAsync(Clip("two"), Token);
        Assert.Empty((await _pc.Manager.SendClipAsync(Clip("two"), Token)).Deliveries);
        // Its clipboard holds something else by now.
        Assert.Single((await _pc.Manager.SendClipAsync(Clip("one"), Token)).Deliveries);

        // Copying the same again is how to try again.
        _lan.SwitchedOff.Add(_phone.Host);
        await _pc.Manager.SendClipAsync(Clip("three"), Token);
        _lan.SwitchedOff.Clear();
        var again = await _pc.Manager.SendClipAsync(Clip("three"), Token);
        Assert.Equal(ClipDeliveryOutcome.Delivered, Assert.Single(again.Deliveries).Outcome);

        // Nobody told us what it copied meanwhile.
        await _pc.Manager.SetDevicePausedAsync(_phone.Identity.Id, true);
        await _pc.Manager.SetDevicePausedAsync(_phone.Identity.Id, false);
        Assert.Single((await _pc.Manager.SendClipAsync(Clip("three"), Token)).Deliveries);
    }

    [Fact]
    public async Task AClipThatArrivesAfterItsDeviceWasUnpairedIsNotListed()
    {
        await PairAsync();
        _lan.OnRequest = async (_, _) =>
        {
            _lan.OnRequest = null;
            await _pc.Manager.UnpairAsync(_phone.Identity.Id);
        };
        var report = await _pc.Manager.SendClipAsync(Clip("hello"), Token);
        Assert.Equal(ClipDeliveryOutcome.Delivered, Assert.Single(report.Deliveries).Outcome);
        Assert.Empty(_pc.Manager.Snapshot().Activity);
    }

    [Fact]
    public async Task APausedDeviceRefusesAndTheSenderIsTold()
    {
        await PairAsync();
        await _phone.Manager.SetDevicePausedAsync(_pc.Identity.Id, true);
        Assert.Equal(DeviceStatus.Paused, PcOnPhone.Status);

        var report = await _pc.Manager.SendClipAsync(Clip("hello"), Token);
        Assert.StartsWith("Not sent to Phone. Sync is paused there", report.Notice);
        Assert.Empty(_phone.Received);
        // A device paused here is not sent to at all.
        Assert.Empty((await _phone.Manager.SendClipAsync(Clip("back"), Token)).Deliveries);

        await _phone.Manager.SetDevicePausedAsync(_pc.Identity.Id, false);
        Assert.Equal(DeviceStatus.Connected, PcOnPhone.Status);
        report = await _pc.Manager.SendClipAsync(Clip("again"), Token);
        Assert.Equal(ClipDeliveryOutcome.Delivered, Assert.Single(report.Deliveries).Outcome);
    }

    [Fact]
    public async Task PausingSyncStopsEverythingAndResumingChecksAgain()
    {
        await PairAsync();
        await _pc.Manager.SetSyncPausedAsync(true);
        Assert.Equal(DeviceStatus.Paused, PhoneOnPc.Status);
        Assert.False(_pc.Manager.Accepts(_phone.Identity.Id));
        Assert.Empty((await _pc.Manager.SendClipAsync(Clip("hello"), Token)).Deliveries);
        Assert.Equal("Sync is paused. Resume it to send.",
            await _pc.Manager.SendFileAsync(NewFile("a.txt"), _phone.Identity.Id));

        await _pc.Manager.SetSyncPausedAsync(false);
        Assert.True(PhoneOnPc.IsReachable);
        Assert.True(_pc.Manager.Accepts(_phone.Identity.Id));
    }

    [Fact]
    public async Task AnAnswerThatArrivesAfterSyncWasPausedIsIgnored()
    {
        await PairAsync();
        var seen = PhoneOnPc.Times.LastSeenAt;
        var held = new TaskCompletionSource();
        _lan.OnRequest = (_, _) => held.Task;
        var check = _pc.Manager.CheckAllAsync();
        await _pc.Manager.SetSyncPausedAsync(true);
        Wait(60);
        held.SetResult();
        await check;
        Assert.Equal(seen, PhoneOnPc.Times.LastSeenAt);
    }

    [Fact]
    public async Task AFileIsFollowedFromStartToFinishOnBothSides()
    {
        await PairAsync();
        var arrived = new List<DeviceActivity>();
        _phone.Manager.FileReceived += arrived.Add;

        Assert.Null(await _pc.Manager.SendFileAsync(NewFile("report.pdf", 2000), _phone.Identity.Id));

        Assert.Equal(("report.pdf", 2000L, ActivityStatus.Done), (PcEntry.Title, PcEntry.ByteCount!.Value, PcEntry.Status));
        var received = Assert.Single(_phone.Manager.Snapshot().Activity);
        Assert.Equal(("report.pdf", 2000L, "PC", ActivityStatus.Done),
            (received.Title, received.ByteCount!.Value, received.DeviceName, received.Status));
        Assert.Equal(2000, new FileInfo(received.SavedPath!).Length);
        Assert.Equal([received], arrived);
        Assert.Empty(PhoneOnPc.Transfers);

        _phone.Manager.SetSavedPath(received.Id, "/elsewhere/report.pdf");
        Assert.Equal("/elsewhere/report.pdf", _phone.Manager.Snapshot().Activity[0].SavedPath);
    }

    [Fact]
    public async Task AFolderArrivesAsAZipAndLeavesNothingBehind()
    {
        await PairAsync();
        var folder = Directory.CreateDirectory(Path.Combine(_lan.Directory, "Trip photos")).FullName;
        File.WriteAllText(Path.Combine(folder, "a.txt"), "a");

        Assert.Null(await _pc.Manager.SendFileAsync(folder, _phone.Identity.Id));

        Assert.Equal("Trip photos.zip", PcEntry.Title);
        var saved = Assert.Single(_phone.Manager.Snapshot().Activity).SavedPath!;
        Assert.Equal(PcEntry.ByteCount, new FileInfo(saved).Length);
        using var archive = ZipFile.OpenRead(saved);
        Assert.Contains("Trip photos/a.txt", archive.Entries.Select(entry => entry.FullName));
        Assert.Empty(Directory.GetFileSystemEntries(_pc.StagingDirectory));
    }

    [Fact]
    public async Task FilesChosenWhileOthersAreBeingSentWaitForTheirTurn()
    {
        await PairAsync();
        var results = await Task.WhenAll(
            _pc.Manager.SendFilesAsync([NewFile("a.txt"), NewFile("b.txt")], _phone.Identity.Id),
            _pc.Manager.SendFilesAsync([NewFile("c.txt")], _phone.Identity.Id));

        Assert.All(results, Assert.Null);
        Assert.Equal(["c.txt", "b.txt", "a.txt"], _phone.Manager.Snapshot().Activity.Select(entry => entry.Title));
    }

    [Fact]
    public async Task OneFileThatFailsDoesNotStopTheOthersButIsReported()
    {
        await PairAsync();
        var missing = Path.Combine(_lan.Directory, "missing.txt");
        Assert.Equal("The file could not be read.",
            await _pc.Manager.SendFilesAsync([missing, NewFile("b.txt")], _phone.Identity.Id));
        Assert.Equal("b.txt", Assert.Single(_phone.Manager.Snapshot().Activity).Title);
    }

    [Fact]
    public async Task AFileThatCannotBeSentSaysWhyInPlainWords()
    {
        await PairAsync();
        var file = NewFile("a.txt");
        Task<string?> Send(string path) => _pc.Manager.SendFilesAsync([path], _phone.Identity.Id);

        Assert.Equal("The file could not be read.", await Send(Path.Combine(_lan.Directory, "missing.txt")));

        await _phone.Manager.SetSyncPausedAsync(true);
        Assert.Equal("Sync is paused on Phone.", await Send(file));
        Assert.Equal("Sync is paused on Phone.", PcEntry.Detail);

        _lan.SwitchedOff.Add(_phone.Host);
        Assert.Equal("Could not reach Phone. Open ClipboardSS on it, on the same Wi-Fi.", await Send(file));

        await _pc.Manager.SetDevicePausedAsync(_phone.Identity.Id, true);
        Assert.Equal("Phone is paused. Resume it to send.", await Send(file));
        Assert.Equal(4, _pc.Manager.Snapshot().Activity.Count(entry => entry.Status == ActivityStatus.Failed));

        await _pc.Manager.UnpairAsync(_phone.Identity.Id);
        Assert.Equal("That device is no longer paired.", await Send(file));
    }

    [Fact]
    public async Task ReceivingAFileCanBeStoppedHereAndTheSenderIsTold()
    {
        await PairAsync();
        _lan.OnRequest = (path, _) => path == "/v1/file/chunk"
            ? _phone.Manager.CancelTransferAsync(Assert.Single(PcOnPhone.Transfers).Id)
            : Task.CompletedTask;

        Assert.Equal("Cancelled on Phone.", await _pc.Manager.SendFileAsync(NewFile("a.txt"), _phone.Identity.Id));

        Assert.Equal((ActivityStatus.Cancelled, "Cancelled on Phone."), (PcEntry.Status, PcEntry.Detail));
        Assert.Equal(ActivityStatus.Cancelled, Assert.Single(_phone.Manager.Snapshot().Activity).Status);
        Assert.Empty(PcOnPhone.Transfers);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task SendingAFileCanBeStopped(bool losesConnection)
    {
        await PairAsync();
        _lan.OnRequest = (path, cancellation) =>
        {
            if (path != "/v1/file/chunk") return Task.CompletedTask;
            _ = _pc.Manager.CancelTransferAsync(Assert.Single(PhoneOnPc.Transfers).Id);
            if (losesConnection) throw new IOException("Connection lost");
            return Task.Delay(Timeout.Infinite, cancellation);
        };

        Assert.Equal("The transfer was cancelled.", await _pc.Manager.SendFileAsync(NewFile("a.txt"), _phone.Identity.Id));

        Assert.Equal(ActivityStatus.Cancelled, PcEntry.Status);
        Assert.Equal(ActivityStatus.Cancelled, Assert.Single(_phone.Manager.Snapshot().Activity).Status);
        Assert.Empty(_phone.SavedFiles);
    }

    [Fact]
    public async Task AFileWhoseSenderDisappearedDoesNotStayUnderWayForever()
    {
        await PairAsync();
        _lan.OnRequest = (path, _) =>
        {
            if (path != "/v1/file/chunk") return Task.CompletedTask;
            _lan.SwitchedOff.Add(_phone.Host);
            throw new IOException("Connection lost");
        };
        Assert.NotNull(await _pc.Manager.SendFileAsync(NewFile("a.txt"), _phone.Identity.Id));
        Assert.Single(PcOnPhone.Transfers);

        Wait(61);
        _phone.Manager.Start();
        await _phone.Eventually(() => PcOnPhone.Transfers.Count == 0);
        var entry = Assert.Single(_phone.Manager.Snapshot().Activity);
        Assert.Equal((ActivityStatus.Failed, "The other device stopped sending."), (entry.Status, entry.Detail));
    }

    [Fact]
    public async Task OneLostCheckDoesNotFailTheFilesThatAreBeingSent()
    {
        await PairAsync();
        var checks = 0;
        _lan.OnRequest = (path, _) => path == LivenessPing.Path && ++checks == 1
            ? throw new IOException("Timed out")
            : Task.CompletedTask;
        Assert.Null(await _pc.Manager.SendFilesAsync([NewFile("a.txt"), NewFile("b.txt")], _phone.Identity.Id));
        Assert.All(_pc.Manager.Snapshot().Activity, entry => Assert.Equal(ActivityStatus.Done, entry.Status));
        Assert.Equal(["a.txt", "b.txt"], _phone.SavedFiles.Select(Path.GetFileName).Order());
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task PausingADeviceEndsWhatIsUnderWayWithIt(bool pausedBySender)
    {
        await PairAsync();
        var (app, other) = pausedBySender ? (_pc, _phone) : (_phone, _pc);
        _lan.OnRequest = async (path, cancellation) =>
        {
            if (path != "/v1/file/chunk") return;
            await app.Manager.SetDevicePausedAsync(other.Identity.Id, true);
            cancellation.ThrowIfCancellationRequested();
        };

        Assert.NotNull(await _pc.Manager.SendFileAsync(NewFile("a.txt"), _phone.Identity.Id));

        Assert.Empty(PhoneOnPc.Transfers);
        Assert.Empty(PcOnPhone.Transfers);
        Assert.Empty(_phone.SavedFiles);
    }

    /// <summary>A second device next to the phone, which then stops answering without refusing either.</summary>
    private async Task<(App Tablet, TaskCompletionSource PhoneAwake)> AddTabletWhilePhoneHangsAsync()
    {
        await PairAsync();
        var tablet = new App(_lan, "10.0.0.3", "Tablet");
        var key = Enumerable.Repeat((byte)6, 32).ToArray();
        _pc.Store.AddDevice(new PairedDevice(tablet.Identity.Id, "Tablet", tablet.Host), key);
        tablet.Store.AddDevice(new PairedDevice(_pc.Identity.Id, "PC", _pc.Host), key);
        await _pc.Manager.NotePairedAsync(tablet.Identity.Id);
        await _lan.SettleAsync();
        var awake = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        _lan.Hanging = (_phone.Host, awake.Task);
        return (tablet, awake);
    }

    [Fact]
    public async Task WhatOneDeviceGotIsListedAtOnceWhileAnotherDoesNotAnswer()
    {
        var (tablet, awake) = await AddTabletWhilePhoneHangsAsync();
        using var _ = tablet;
        var sending = _pc.Manager.SendClipAsync(Clip("hello"), Token);
        await _pc.Eventually(() => _pc.Manager.Snapshot().Activity.Count == 1);
        Assert.Equal((tablet.Identity.Id, ActivityStatus.Done), (PcEntry.DeviceId, PcEntry.Status));

        awake.SetResult();
        Assert.Equal(2, (await sending).Deliveries.Count);
        Assert.Equal(2, _pc.Manager.Snapshot().Activity.Count);
    }

    [Fact]
    public async Task AFailureIsReportedAtOnceWhileAnotherDeviceDoesNotAnswer()
    {
        var (tablet, awake) = await AddTabletWhilePhoneHangsAsync();
        using var _ = tablet;
        _lan.SwitchedOff.Add(tablet.Host);
        string? told = null;
        var clip = Clip("hello");
        var sending = _pc.Manager.SendClipAsync(clip, Token, news => Volatile.Write(ref told, news));
        await _pc.Eventually(() => Volatile.Read(ref told) == "Not sent to Tablet. It could not be reached.");

        // Copying it again tries the tablet again, without waiting for the phone.
        _lan.SwitchedOff.Clear();
        var again = await _pc.Manager.SendClipAsync(clip, Token);
        Assert.Equal((tablet.Identity.Id, ClipDeliveryOutcome.Delivered),
            (Assert.Single(again.Deliveries).DeviceId, again.Deliveries[0].Outcome));

        _lan.SwitchedOff.Add(_phone.Host);
        awake.SetResult();
        Assert.Equal("Not sent to Tablet and Phone. It could not be reached.", (await sending).Notice);
        Assert.Equal("Not sent to Tablet and Phone. It could not be reached.", Volatile.Read(ref told));
    }

    [Fact]
    public async Task UnpairingForgetsTheDeviceAndWhatWasExchangedWithIt()
    {
        await PairAsync();
        await _pc.Manager.SendClipAsync(Clip("hello"), Token);
        await _pc.Manager.UnpairAsync(_phone.Identity.Id);

        Assert.Empty(_pc.Store.Devices);
        Assert.Null(_pc.Store.GetKey(_phone.Identity.Id));
        Assert.Empty(_pc.Manager.Snapshot().Devices);
        Assert.Empty(_pc.Manager.Snapshot().Activity);
        Assert.DoesNotContain(_phone.Identity.Id.ToString(), File.ReadAllText(_pc.ActivityPath));

        // It still pings us, which must not bring it back; nor may a request that was already let through.
        await _phone.Manager.CheckAllAsync();
        _pc.Manager.NoteContact(_phone.Identity.Id, _phone.Host);
        _pc.Manager.ClearActivity();
        Assert.Empty(_pc.Manager.Snapshot().Devices);
        Assert.DoesNotContain(_phone.Identity.Id.ToString(), File.ReadAllText(_pc.ActivityPath));
    }

    [Fact]
    public async Task TheListAndTheLastTimesAreStillThereAfterARestart()
    {
        await PairAsync();
        await _pc.Manager.SendClipAsync(Clip("hello"), Token);
        _pc.Manager.Dispose();

        using var restarted = _pc.NewManager();
        var snapshot = restarted.Snapshot();
        Assert.Equal("Phone", Assert.Single(snapshot.Activity).DeviceName);
        var now = _lan.Now.AddTicks(-(_lan.Now.Ticks % TimeSpan.TicksPerSecond));
        Assert.Equal((now, now), (Assert.Single(snapshot.Devices).Times.LastSentAt, snapshot.Devices[0].Times.LastSeenAt));

        restarted.ClearActivity();
        Assert.Empty(restarted.Snapshot().Activity);
        Assert.Equal(now, restarted.Snapshot().Devices[0].Times.LastSentAt);
    }

    [Fact]
    public async Task ARequestFromAnUnpairedDeviceChangesNothing()
    {
        var changes = 0;
        _pc.Manager.Changed += () => changes++;
        _phone.Store.AddDevice(new PairedDevice(_pc.Identity.Id, "PC", _pc.Host), new byte[32]);
        Assert.False(await _phone.Manager.CheckDeviceAsync(_pc.Identity.Id));
        var report = await _phone.Manager.SendClipAsync(Clip("x"), Token);
        Assert.NotEqual(ClipDeliveryOutcome.Delivered, Assert.Single(report.Deliveries).Outcome);
        _pc.Manager.NoteContact(_phone.Identity.Id, _phone.Host);
        _pc.Manager.NoteClipReceived(new ClipPayload
        {
            Id = Guid.NewGuid(),
            Type = ClipType.Text,
            CreatedAt = _lan.Now,
            PreviewText = "x",
            ContentHash = "x",
            SourceDeviceName = "Phone",
        }, _phone.Identity.Id);
        Assert.Equal(0, changes);
        Assert.Empty(_pc.Manager.Snapshot().Activity);
    }

    [Fact]
    public async Task HandlesRequestsFromManyThreadsAtOnce()
    {
        await PairAsync();
        await Parallel.ForAsync(0, 200, Token, async (index, cancellation) =>
        {
            switch (index % 5)
            {
                case 0: await _phone.Manager.CheckAllAsync(); break;
                case 1: await _pc.Manager.CheckAllAsync(); break;
                case 2: await _phone.Manager.SendClipAsync(Clip($"{index}"), cancellation); break;
                case 3: _pc.Manager.ClearActivity(); break;
                default: Assert.Single(_pc.Manager.Snapshot().Devices); break;
            }
        });
        Assert.Equal(DeviceStatus.Connected, PhoneOnPc.Status);
    }

    /// <summary>Delivers requests between apps by address, straight to the other app's router.</summary>
    private sealed class Lan : IDisposable
    {
        private readonly TemporaryDirectory _directory = new();
        public string Directory => _directory.Path;
        public DateTimeOffset Now { get; set; } = DateTimeOffset.UtcNow;
        public Dictionary<string, App> Apps { get; } = [];
        /// <summary>Hosts that do not answer; they can still send.</summary>
        public HashSet<string> SwitchedOff { get; } = [];
        /// <summary>A host that keeps its senders waiting until the task ends, like a phone that is asleep.</summary>
        public (string Host, Task Awake)? Hanging { get; set; }
        /// <summary>Answers every request instead of the app at its address.</summary>
        public Func<string, HttpResponse>? Answer { get; set; }
        /// <summary>Runs before a request is delivered.</summary>
        public Func<string, CancellationToken, Task>? OnRequest { get; set; }

        public void Move(App app, string host)
        {
            Apps.Remove(app.Host);
            app.Host = host;
            Apps[host] = app;
        }

        private int _underWay;

        /// <summary>Waits for requests a device sends on its own, such as the ping back after a contact.</summary>
        public async Task SettleAsync()
        {
            do await Task.Delay(20);
            while (Volatile.Read(ref _underWay) > 0);
        }

        public async Task<byte[]> DeliverAsync(byte[] data, string from, string to, CancellationToken cancellationToken)
        {
            Interlocked.Increment(ref _underWay);
            try
            {
                await Task.Yield();
                if (Hanging is { } hanging && hanging.Host == to) await hanging.Awake.WaitAsync(cancellationToken);
                if (SwitchedOff.Contains(to) || !Apps.TryGetValue(to, out var app)) throw new IOException("No route to host");
                var request = HttpCodec.ParseRequest(data);
                if (OnRequest is { } hook) await hook(request.Path, cancellationToken);
                return HttpCodec.EncodeResponse(
                    Answer?.Invoke(request.Path) ?? await app.Router.RouteAsync(request, from, cancellationToken));
            }
            finally
            {
                Interlocked.Decrement(ref _underWay);
            }
        }

        public void Dispose() => _directory.Dispose();
    }

    private sealed class App : IClipServerBackend, IDeviceNetwork, IPeerTransport, IDisposable
    {
        private readonly Lan _lan;
        private readonly FileReceiver _receiver;
        private readonly string _directory;

        public App(Lan lan, string host, string name)
        {
            _lan = lan;
            Host = host;
            Identity = new DeviceIdentity(Guid.NewGuid(), name);
            _directory = Path.Combine(lan.Directory, name);
            Store = new PairedDeviceStore(Path.Combine(_directory, "paired.json"), new InMemoryPairKeyStorage());
            _receiver = new FileReceiver(Path.Combine(_directory, "parts"), () => DownloadsDirectory, () => lan.Now, () => long.MaxValue);
            Router = new ClipServerRouter(Identity, this);
            Manager = NewManager();
            lan.Apps[host] = this;
        }

        public string Host { get; set; }
        public DeviceIdentity Identity { get; }
        public PairedDeviceStore Store { get; }
        public ClipServerRouter Router { get; }
        public DeviceManager Manager { get; }
        public List<ClipPayload> Received { get; } = [];
        public string ActivityPath => Path.Combine(_directory, "activity.json");
        public string StagingDirectory => Path.Combine(_directory, "staging");
        private string DownloadsDirectory => Path.Combine(_directory, "downloads");
        public string[] SavedFiles => Directory.Exists(DownloadsDirectory) ? Directory.GetFiles(DownloadsDirectory) : [];

        public DeviceManager NewManager() => new(
            Store,
            new ClipSender(Identity, Store, this, _directory),
            new FileSender(Identity, Store, this),
            _receiver,
            this,
            ActivityPath,
            StagingDirectory,
            () => _lan.Now);

        public async Task Eventually(Func<bool> condition)
        {
            for (var attempt = 0; attempt < 200 && !condition(); attempt++) await Task.Delay(10, Token);
            Assert.True(condition());
        }

        public Task<byte[]> SendAsync(byte[] data, Peer peer, TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
            _lan.DeliverAsync(data, Host, peer.Host, cancellationToken);

        public IReadOnlyList<Peer> VisiblePeers => [];
        public Task<PingOutcome> PingAsync(string host, Guid deviceId, byte[] pairKey, CancellationToken cancellationToken) =>
            LivenessPing.PingAsync(host, deviceId, Identity.Id, pairKey,
                (data, token) => _lan.DeliverAsync(data, Host, host, token), cancellationToken: cancellationToken);
        public Task<IReadOnlyList<Peer>> SweepAsync(CancellationToken cancellationToken) =>
            Task.FromResult<IReadOnlyList<Peer>>(_lan.Apps.Values
                .Where(app => app != this && !_lan.SwitchedOff.Contains(app.Host))
                .Select(app => new Peer(app.Identity.Id, app.Identity.Name, app.Host, 51888))
                .ToArray());

        public byte[]? GetPairKey(Guid deviceId) => Store.GetKey(deviceId);
        public bool IsConnected(Guid deviceId) => Manager.Accepts(deviceId);
        public void NoteContact(Guid deviceId, string remoteHost) => Manager.NoteContact(deviceId, remoteHost);
        public ReceiveResult Receive(ClipPayload payload, Guid sourceDeviceId, DateTimeOffset sentAt)
        {
            lock (Received) Received.Add(payload);
            Manager.NoteClipReceived(payload, sourceDeviceId);
            return new(ReceiveStatus.Added, null);
        }
        public Task<FileReceiveResult> HandleFileOfferAsync(FileOfferPayload offer, byte[] pairKey, Guid sourceDeviceId, CancellationToken cancellationToken) =>
            _receiver.OfferAsync(offer, pairKey, sourceDeviceId, cancellationToken);
        public Task<FileReceiveResult> HandleFileChunkAsync(string transferId, int chunkIndex, byte[] body, CancellationToken cancellationToken) =>
            _receiver.ChunkAsync(transferId, chunkIndex, body, cancellationToken);
        public Task<FileReceiveResult> HandleFileFinishAsync(string transferId, Guid sourceDeviceId, CancellationToken cancellationToken) =>
            _receiver.FinishAsync(transferId, sourceDeviceId, cancellationToken);
        public Task<FileReceiveResult> HandleFileCancelAsync(string transferId, Guid sourceDeviceId, CancellationToken cancellationToken) =>
            _receiver.CancelAsync(transferId, sourceDeviceId, cancellationToken);
        public Task<PairStartResponse> HandlePairStartAsync(PairStartRequest request, string remoteHost, CancellationToken cancellationToken) =>
            throw new NotSupportedException();
        public Task<PairConfirmOutcome> HandlePairConfirmAsync(PairConfirmRequest request, CancellationToken cancellationToken) =>
            throw new NotSupportedException();

        public void Dispose()
        {
            Manager.Dispose();
            _receiver.Dispose();
        }
    }

    private sealed class InMemoryPairKeyStorage : IPairKeyStorage
    {
        private readonly Dictionary<Guid, byte[]> _keys = [];
        public void StoreKey(ReadOnlySpan<byte> key, Guid deviceId) => _keys[deviceId] = key.ToArray();
        public byte[]? GetKey(Guid deviceId) => _keys.GetValueOrDefault(deviceId)?.ToArray();
        public void DeleteKey(Guid deviceId) => _keys.Remove(deviceId);
    }
}
