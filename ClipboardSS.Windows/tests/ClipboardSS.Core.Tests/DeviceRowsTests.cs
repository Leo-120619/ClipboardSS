using System.Collections.ObjectModel;
using System.Collections.Specialized;
using System.Globalization;
using ClipboardSS.App.UI;
using ClipboardSS.Core.Models;
using ClipboardSS.Core.Sync;

namespace ClipboardSS.Core.Tests;

// The rows live in WinApp; they are linked into this project (see the csproj) so these tests run off Windows.
// The words are the ones devices_screen_test.dart expects.
public sealed class DeviceRowsTests
{
    private static readonly DateTimeOffset Now = new(new DateTime(2026, 5, 4, 14, 30, 0));
    private static readonly PairedDevice Phone = new(Guid.NewGuid(), "Phone", "10.0.0.2");

    public DeviceRowsTests() => CultureInfo.CurrentCulture = CultureInfo.GetCultureInfo("en-GB");

    private static DateTimeOffset Ago(double minutes) => Now.AddMinutes(-minutes);

    private static DeviceSnapshot Snapshot(
        DeviceStatus status,
        PairedDevice? device = null,
        DeviceTimes? times = null,
        DateTimeOffset? since = null,
        bool syncPaused = false,
        params DeviceActivity[] transfers) =>
        new(device ?? Phone, status, status == DeviceStatus.Connected, syncPaused, since, times ?? new DeviceTimes(), transfers);

    private static DeviceRow Row(DeviceSnapshot snapshot)
    {
        var row = new DeviceRow();
        row.Show(snapshot, Now);
        return row;
    }

    private static DeviceActivity File(ActivityStatus status, bool sent = true, string name = "report.pdf") =>
        new(name, Phone.Id, "Phone", sent ? ActivityDirection.Sent : ActivityDirection.Received, ActivityKind.File, Ago(3))
        {
            FileName = name,
            ByteCount = 4_200_000,
            Status = status,
            FinishedAt = status == ActivityStatus.InProgress ? null : Ago(2),
        };

    private static ActivityRow Row(DeviceActivity entry)
    {
        var row = new ActivityRow();
        row.Show(entry, Now);
        return row;
    }

    [Fact]
    public void AConnectedDeviceSaysSinceWhenAndWhatWasExchanged()
    {
        var row = Row(Snapshot(DeviceStatus.Connected, since: Ago(20), times: new DeviceTimes
        {
            LastSeenAt = Now,
            LastSentAt = Ago(5),
            LastReceivedAt = Ago(60 * 26),
        }));
        Assert.Equal(("Connected", " since 14:10", Tone.Good), (row.StatusLabel, row.StatusDetail, row.Tone));
        Assert.Equal(("Sent 5 min. ago", "Received yesterday, 12:30"), (row.LastSent, row.LastReceived));
        Assert.Null(row.Advice);
        Assert.Null(row.LastFailure);
        Assert.True(row.CanSend);
        Assert.True(row.CanPause);
        Assert.False(row.ShowsCheckAgain);
        Assert.False(row.CanResume);
        Assert.False(row.IsUnused);
        Assert.Equal("Address: 10.0.0.2", row.Address);

        Assert.Equal(" since yesterday, 12:30", Row(Snapshot(DeviceStatus.Connected, since: Ago(60 * 26))).StatusDetail);
        Assert.Equal(" since 1 May, 14:30", Row(Snapshot(DeviceStatus.Connected, since: Ago(60 * 72))).StatusDetail);
        Assert.True(Row(Snapshot(DeviceStatus.Connected)).IsUnused);
    }

    [Fact]
    public void ADeviceThatIsAwaySaysWhenItWasLastSeen()
    {
        var row = Row(Snapshot(DeviceStatus.Offline, times: new DeviceTimes { LastSeenAt = Ago(7) }));
        Assert.Equal(("Offline", " \u00B7 last seen 7 min. ago", Tone.Muted), (row.StatusLabel, row.StatusDetail, row.Tone));
        Assert.True(row.ShowsCheckAgain);
        Assert.True(row.CanCheckAgain);
        Assert.False(row.CanSend);
        Assert.Equal(" \u00B7 not seen yet", Row(Snapshot(DeviceStatus.Offline)).StatusDetail);

        row = Row(Snapshot(DeviceStatus.Checking));
        Assert.Equal(("Checking\u2026", ""), (row.StatusLabel, row.StatusDetail));
        Assert.False(row.CanCheckAgain);
    }

    [Fact]
    public void AOneWayLinkIsAWarningThatSaysWhatToDo()
    {
        var row = Row(Snapshot(DeviceStatus.SendOnly));
        Assert.Equal(Tone.Warning, row.Tone);
        Assert.Equal("You can send to Phone, but it has not checked in here. Open ClipboardSS on Phone.", row.Advice);
        Assert.True(row.CanSend);
        Assert.False(row.IsUnused);
        Assert.False(Row(Snapshot(DeviceStatus.ReceiveOnly)).CanSend);
    }

    [Fact]
    public void ADeviceThatNeedsPairingOffersToUnpair()
    {
        var row = Row(Snapshot(DeviceStatus.NeedsPairing));
        Assert.Equal(("Needs pairing", Tone.Warning), (row.StatusLabel, row.Tone));
        Assert.Equal("Phone is no longer paired with this device. Unpair it here, then pair them again.", row.Advice);
        Assert.True(row.NeedsPairing);
        Assert.False(row.CanPause || row.CanSend || row.ShowsCheckAgain || row.CanResume);

        row = Row(Snapshot(DeviceStatus.Offline));
        Assert.False(row.NeedsPairing);
        Assert.True(row.CanPause);
    }

    [Fact]
    public void AFailedSendSaysWhenAndWhy()
    {
        var times = new DeviceTimes { LastFailedAt = Ago(0.5), LastFailure = "It could not be reached." };
        Assert.Equal("Last send failed just now. It could not be reached.", Row(Snapshot(DeviceStatus.Offline, times: times)).LastFailure);
        Assert.Equal("Last send failed just now.", Row(Snapshot(DeviceStatus.Offline, times: times with { LastFailure = null })).LastFailure);
    }

    [Fact]
    public void APausedDeviceOffersToResume()
    {
        var paused = Phone with { Connected = false };
        var row = Row(Snapshot(DeviceStatus.Paused, paused));
        Assert.Equal("Nothing is sent or received until you resume.", row.Advice);
        Assert.True(row.CanResume);
        Assert.False(row.CanPause || row.CanSend || row.ShowsCheckAgain);

        // While everything is paused, the switch for that is the only one that counts.
        foreach (var device in new[] { Phone, paused })
        {
            row = Row(Snapshot(DeviceStatus.Paused, device, syncPaused: true));
            Assert.Equal("Sync is paused for all devices.", row.Advice);
            Assert.False(row.CanResume || row.CanPause || row.CanSend || row.ShowsCheckAgain);
        }
    }

    [Fact]
    public void TransfersShowTheirProgressInTheCard()
    {
        var sending = File(ActivityStatus.InProgress);
        var receiving = File(ActivityStatus.InProgress, sent: false, name: "photo.jpg") with { Progress = 0.429 };
        var row = Row(Snapshot(DeviceStatus.Connected, transfers: [sending, receiving]));
        Assert.Equal(["Sending report.pdf", "Receiving photo.jpg"], row.Transfers.Select(transfer => transfer.Title));
        Assert.Equal(["Starting\u2026", "42%"], row.Transfers.Select(transfer => transfer.ProgressText));
        Assert.Equal([true, false], row.Transfers.Select(transfer => transfer.IsStarting));
    }

    [Theory]
    [InlineData(ActivityStatus.Done, true, "Sent to Phone \u00B7 4.2 MB", "ArrowUp24", Tone.Muted)]
    [InlineData(ActivityStatus.Done, false, "Received from Phone \u00B7 4.2 MB", "ArrowDown24", Tone.Muted)]
    [InlineData(ActivityStatus.Unconfirmed, true, "Sent to Phone \u00B7 4.2 MB", "QuestionCircle24", Tone.Warning)]
    [InlineData(ActivityStatus.Failed, true, "Not sent to Phone \u00B7 4.2 MB", "ErrorCircle24", Tone.Bad)]
    [InlineData(ActivityStatus.Failed, false, "Not received from Phone \u00B7 4.2 MB", "ErrorCircle24", Tone.Bad)]
    [InlineData(ActivityStatus.Cancelled, true, "Sending to Phone was cancelled \u00B7 4.2 MB", "Prohibited24", Tone.Muted)]
    [InlineData(ActivityStatus.Cancelled, false, "Receiving from Phone was cancelled \u00B7 4.2 MB", "Prohibited24", Tone.Muted)]
    public void FinishedEntriesSayWhatHappened(ActivityStatus status, bool sent, string summary, string symbol, Tone tone)
    {
        var row = Row(File(status, sent) with { Detail = "Why" });
        Assert.Equal((summary, symbol, tone, "2 min. ago", "Why"), (row.Summary, row.Symbol, row.Tone, row.Time, row.Detail));
    }

    [Fact]
    public void AClipIsListedWithoutASize()
    {
        var row = Row(new DeviceActivity("1", Phone.Id, "Phone", ActivityDirection.Sent, ActivityKind.Text, Now)
        {
            Status = ActivityStatus.Done,
            FinishedAt = Now,
        });
        Assert.Equal(("Text", "Sent to Phone", "Just now"), (row.Title, row.Summary, row.Time));
    }

    [Fact]
    public void TheMainWindowSaysHowTheDevicesAreDoing()
    {
        static DevicesSummary Summary(params DeviceSnapshot[] devices) =>
            DevicesSummary.For(new DevicesSnapshot(Now, false, devices, []));
        var mac = Snapshot(DeviceStatus.Connected, new PairedDevice(Guid.NewGuid(), "Mac", null));

        Assert.Equal(new DevicesSummary("No devices yet", Tone.Muted), Summary());
        Assert.Equal(new DevicesSummary("No device connected", Tone.Muted), Summary(Snapshot(DeviceStatus.Offline)));
        Assert.Equal(new DevicesSummary("Phone: Needs update", Tone.Warning), Summary(Snapshot(DeviceStatus.NeedsUpdate)));
        Assert.Equal(new DevicesSummary("No device connected", Tone.Muted),
            Summary(Snapshot(DeviceStatus.NeedsUpdate), mac with { Status = DeviceStatus.SendOnly }));
        Assert.Equal(new DevicesSummary("Connected to Mac", Tone.Good), Summary(Snapshot(DeviceStatus.NeedsUpdate), mac));
        Assert.Equal(new DevicesSummary("2 devices connected", Tone.Good), Summary(Snapshot(DeviceStatus.Connected), mac));

        var busy = new DevicesSnapshot(Now, false, [mac], [File(ActivityStatus.Done), File(ActivityStatus.InProgress, name: "a.zip")]);
        Assert.Equal(new DevicesSummary("Sending a.zip \u00B7 Starting\u2026", Tone.Good), DevicesSummary.For(busy));
        Assert.Equal(new DevicesSummary("Sync paused", Tone.Warning), DevicesSummary.For(busy with { IsSyncPaused = true }));
    }

    [Fact]
    public void AListKeepsTheRowsOfWhatIsStillThere()
    {
        var rows = new ObservableCollection<PeerRow>();
        var changes = new List<NotifyCollectionChangedAction>();
        rows.CollectionChanged += (_, args) => changes.Add(args.Action);
        Peer Named(string name, Guid id) => new(id, name, "10.0.0.3", 51888);
        var (a, b, c) = (Guid.NewGuid(), Guid.NewGuid(), Guid.NewGuid());

        rows.Show([Named("A", a), Named("B", b)], peer => peer.Id, Now);
        var first = rows[0];
        var second = rows[1];
        second.IsSelected = true;
        var updates = 0;
        second.PropertyChanged += (_, _) => updates++;
        changes.Clear();

        rows.Show([Named("A", a), Named("B2", b)], peer => peer.Id, Now);
        Assert.Empty(changes);
        Assert.Equal(("B2", true, 1), (second.Name, second.IsSelected, updates));

        // The first one goes: the others stay where they are instead of being moved.
        rows.Show([Named("B2", b), Named("C", c)], peer => peer.Id, Now);
        Assert.Equal([NotifyCollectionChangedAction.Remove, NotifyCollectionChangedAction.Add], changes);
        Assert.Same(second, rows[0]);

        rows.Show([Named("C", c), Named("A", a), Named("B2", b)], peer => peer.Id, Now);
        Assert.Equal(["C", "A", "B2"], rows.Select(row => row.Name));
        Assert.Same(second, rows[2]);
        Assert.NotSame(first, rows[1]);
    }
}
