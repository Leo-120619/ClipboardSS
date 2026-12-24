using ClipboardSS.Core.Models;
using ClipboardSS.Core.Sync;

namespace ClipboardSS.Core.Tests;

/// <summary>The status and tracker cases are the same in DeviceLinkTests.swift and device_link_test.dart.</summary>
public sealed class DeviceLinkTests
{
    private static readonly Guid Id = Guid.Parse("6dfa617f-028a-41af-a8af-b4f371e62fff");
    private static readonly DateTimeOffset Start = new(2026, 12, 20, 9, 0, 0, TimeSpan.Zero);
    private readonly DeviceLinkTracker _tracker = new();

    private static DateTimeOffset At(int seconds) => Start.AddSeconds(seconds);

    private static DeviceStatus Status(
        bool paused = false, bool needsUpdate = false, bool clockOutOfSync = false,
        bool reachable = false, bool heard = false, bool checking = false, bool notPaired = false) =>
        DeviceStatuses.Resolve(paused, needsUpdate, clockOutOfSync, reachable, heard, checking, notPaired);

    private void Check(int seconds, bool answered, bool definite = false) =>
        _tracker.NoteCheck(Id, _tracker.BeginCheck(), answered, At(seconds), definite);

    [Fact]
    public void IsConnectedOnlyWhenBothDirectionsWork()
    {
        Assert.Equal(DeviceStatus.Connected, Status(reachable: true, heard: true));
        Assert.Equal(DeviceStatus.SendOnly, Status(reachable: true));
        Assert.Equal(DeviceStatus.ReceiveOnly, Status(heard: true));
        Assert.Equal(DeviceStatus.Offline, Status());
    }

    [Fact]
    public void SaysItIsCheckingInsteadOfGuessing()
    {
        Assert.Equal(DeviceStatus.Checking, Status(checking: true));
        Assert.Equal(DeviceStatus.Checking, Status(checking: true, reachable: true));
        Assert.Equal(DeviceStatus.Checking, Status(checking: true, heard: true));
        Assert.Equal(DeviceStatus.Connected, Status(checking: true, reachable: true, heard: true));
    }

    [Fact]
    public void NamesWhatStopsSyncingBeforeTheStateOfTheLink()
    {
        Assert.Equal(DeviceStatus.Paused, Status(paused: true, needsUpdate: true, reachable: true, heard: true));
        Assert.Equal(DeviceStatus.NeedsUpdate, Status(needsUpdate: true, clockOutOfSync: true));
        Assert.Equal(DeviceStatus.ClockOutOfSync, Status(clockOutOfSync: true, heard: true));
    }

    [Fact]
    public void ARefusalOnlyExplainsWhyADeviceIsOffline()
    {
        Assert.Equal(DeviceStatus.NeedsPairing, Status(notPaired: true));
        Assert.Equal(DeviceStatus.Paused, Status(notPaired: true, paused: true));
        Assert.Equal(DeviceStatus.Checking, Status(notPaired: true, checking: true));
        // Anyone can send a refusal; what the device itself sent with our key says otherwise.
        Assert.Equal(DeviceStatus.ReceiveOnly, Status(notPaired: true, heard: true));
        Assert.Equal(DeviceStatus.SendOnly, Status(notPaired: true, reachable: true));
    }

    [Fact]
    public void ExplainsEveryStateTheUserCanDoSomethingAbout()
    {
        foreach (var status in Enum.GetValues<DeviceStatus>().Where(status => status.IsWarning()))
            Assert.NotNull(status.Advice("Mac"));
        Assert.Contains("on Mac", DeviceStatus.NeedsUpdate.Advice("Mac"));
    }

    [Fact]
    public void LinkLocalAndLoopbackSourcesAreNotNominated()
    {
        Assert.Equal("192.168.0.9", DeviceLinkTracker.NominableHost("192.168.0.9"));
        Assert.Equal("192.168.0.9", DeviceLinkTracker.NominableHost("::ffff:192.168.0.9"));
        Assert.Null(DeviceLinkTracker.NominableHost("fe80::1c2f"));
        Assert.Null(DeviceLinkTracker.NominableHost("127.0.0.1"));
        Assert.Null(DeviceLinkTracker.NominableHost(""));
    }

    [Fact]
    public void AContactIsHeardFor15SecondsAndItsAddressNominatedFor60()
    {
        _tracker.NoteContact(Id, "10.0.0.44", At(0));
        Assert.True(_tracker.Refresh(At(0)));
        Assert.True(_tracker.IsHeard(Id));
        Assert.False(_tracker.Refresh(At(15)));

        Assert.True(_tracker.Refresh(At(16)));
        Assert.False(_tracker.IsHeard(Id));
        Assert.Equal("10.0.0.44", _tracker.RecentHosts(At(60))[Id]);
        Assert.Empty(_tracker.RecentHosts(At(61)));
    }

    [Fact]
    public void AContactWithoutAUsableAddressKeepsTheLastGoodOne()
    {
        _tracker.NoteContact(Id, "10.0.0.44", At(0));
        _tracker.NoteContact(Id, "fe80::1c2f", At(5));
        Assert.Equal("10.0.0.44", _tracker.RecentHosts(At(5))[Id]);
    }

    [Fact]
    public void OneMissedCheckDoesNotMakeADeviceUnreachableTwoDo()
    {
        Check(0, answered: true);
        Check(5, answered: false);
        Assert.True(_tracker.IsReachable(Id));
        Check(10, answered: true);
        Check(15, answered: false);
        Assert.True(_tracker.IsReachable(Id));
        Check(20, answered: false);
        Assert.False(_tracker.IsReachable(Id));
    }

    [Fact]
    public void ADeviceThatLeftIsNotSaidToStillReachThisOne()
    {
        Check(0, answered: true);
        _tracker.NoteContact(Id, "10.0.0.44", At(4));
        Check(5, answered: false);
        _tracker.Refresh(At(5));
        Assert.True(_tracker.IsHeard(Id), "one lost packet");
        Check(10, answered: false);
        _tracker.Refresh(At(10));
        Assert.False(_tracker.IsHeard(Id));

        // It does reach this one: something is in the way in the other direction.
        _tracker.NoteContact(Id, "10.0.0.44", At(11));
        _tracker.Refresh(At(11));
        Assert.True(_tracker.IsHeard(Id));
        Check(15, answered: false);
        _tracker.Refresh(At(15));
        Assert.True(_tracker.IsHeard(Id));
    }

    [Fact]
    public void ADefiniteMissCountsAtOnce()
    {
        Check(0, answered: true);
        Check(5, answered: false, definite: true);
        Assert.False(_tracker.IsReachable(Id));
    }

    [Fact]
    public void ASlowCheckCannotUndoANewerOne()
    {
        var slow = _tracker.BeginCheck();
        Check(1, answered: true);
        _tracker.NoteCheck(Id, slow, answered: false, At(2), definite: true);
        Assert.True(_tracker.IsReachable(Id));
    }

    [Fact]
    public void ASlowCheckThatFindsTheDeviceCounts()
    {
        var slow = _tracker.BeginCheck();
        var next = _tracker.BeginCheck();
        Check(1, answered: false, definite: true);
        _tracker.NoteCheck(Id, slow, answered: true, At(2));
        Assert.True(_tracker.IsReachable(Id));
        _tracker.NoteCheck(Id, next, answered: false, At(3), definite: true);
        Assert.True(_tracker.IsReachable(Id));
    }

    [Fact]
    public void KnowsSinceWhenBothDirectionsWork()
    {
        Check(0, answered: true);
        _tracker.Refresh(At(0));
        Assert.Null(_tracker.ConnectedSince(Id));

        _tracker.NoteContact(Id, "10.0.0.44", At(3));
        _tracker.Refresh(At(3));
        Check(5, answered: true);
        _tracker.Refresh(At(5));
        Assert.Equal(At(3), _tracker.ConnectedSince(Id));

        _tracker.Refresh(At(30));
        Assert.Null(_tracker.ConnectedSince(Id));
    }

    [Fact]
    public void GivesADeviceTimeToCheckInBeforeCallingItOneWay()
    {
        Assert.True(_tracker.IsSettling(Id, At(0)));
        Check(0, answered: true);
        Assert.True(_tracker.IsSettling(Id, At(14)));
        Assert.False(_tracker.IsSettling(Id, At(15)));
        Check(16, answered: false, definite: true);
        Assert.False(_tracker.IsSettling(Id, At(16)));
    }

    [Fact]
    public void ForgetsUnpairedDevices()
    {
        _tracker.NoteContact(Id, "10.0.0.44", At(0));
        Check(0, answered: true);
        _tracker.Refresh(At(0));
        _tracker.Retain(new HashSet<Guid>());
        Assert.False(_tracker.IsHeard(Id));
        Assert.Empty(_tracker.ReachableIds);
        Assert.Empty(_tracker.RecentHosts(At(0)));
        Assert.Null(_tracker.ConnectedSince(Id));
    }

    [Fact]
    public async Task TheAddressADeviceContactedUsFromIsPingedFirst()
    {
        var device = new PairedDevice(Id, "Mac", "10.0.0.9");
        Assert.Equal(["10.0.0.44", "10.0.0.9"], DeviceLiveness.CandidateHosts(device, [], "10.0.0.44"));
        Assert.Equal(["10.0.0.9"], DeviceLiveness.CandidateHosts(device, [], "10.0.0.9"));

        var report = await DeviceLiveness.ResolveAsync(
            [device], [],
            (_, host, _) => Task.FromResult(host == "10.0.0.44" ? PingOutcome.Alive : PingOutcome.Unverified),
            TestContext.Current.CancellationToken,
            new Dictionary<Guid, string> { [Id] = "10.0.0.44" });
        Assert.Equal("10.0.0.44", report.VerifiedHosts[Id]);
        Assert.Equal("10.0.0.44", DeviceLiveness.HostUpdates([device], report)[Id]);
    }
}
