using System.Text.Json.Nodes;
using ClipboardSS.Core.Sync;

namespace ClipboardSS.Core.Tests;

/// <summary>The same cases are in DeviceActivityTests.swift and device_activity_test.dart.</summary>
public sealed class DeviceActivityTests
{
    private static readonly Guid Mac = Guid.Parse("6dfa617f-028a-41af-a8af-b4f371e62fff");
    private static readonly Guid Phone = Guid.Parse("550e8400-e29b-41d4-a716-446655440000");
    private static readonly DateTimeOffset Start = new(2026, 12, 20, 9, 0, 0, TimeSpan.Zero);
    private readonly DeviceActivityLog _log = new();

    private static DeviceActivity Entry(
        string id,
        Guid? device = null,
        ActivityDirection direction = ActivityDirection.Sent,
        ActivityKind kind = ActivityKind.Text,
        ActivityStatus status = ActivityStatus.Done,
        DateTimeOffset? at = null,
        string? detail = null,
        string? fileName = null) =>
        new(id, device ?? Mac, "Mac", direction, kind, at ?? Start)
        {
            FinishedAt = status == ActivityStatus.InProgress ? null : at ?? Start,
            Status = status,
            Detail = detail,
            FileName = fileName,
        };

    [Fact]
    public void ListsTheNewestFirstAndKeepsTheLast50For7Days()
    {
        _log.Add(Entry("running", status: ActivityStatus.InProgress));
        for (var i = 0; i < 60; i++) _log.Add(Entry($"{i}", at: Start.AddMinutes(i)));
        Assert.Equal("59", _log.Entries[0].Id);
        Assert.Equal(DeviceActivityLog.MaxEntries, _log.Entries.Count);
        // A transfer that is still running is never dropped.
        Assert.NotNull(_log.Find("running"));

        _log.Prune(Start.AddDays(7).AddMinutes(58));
        Assert.Equal(["59", "58", "running"], _log.Entries.Select(entry => entry.Id));
    }

    [Fact]
    public void AFinishedEntryCannotBeReopenedByLateProgress()
    {
        _log.Add(Entry("a", status: ActivityStatus.InProgress));
        Assert.True(_log.Update("a", entry => entry with { Progress = .5 }));
        Assert.Equal(.5, Assert.Single(_log.Active).Progress);
        Assert.True(_log.Update("a", entry => entry with { Status = ActivityStatus.Cancelled, FinishedAt = Start }));
        Assert.False(_log.Update("a", entry => entry with { Progress = .6 }));
        Assert.Equal(ActivityStatus.Cancelled, Assert.Single(_log.Entries).Status);
        Assert.Empty(_log.Active);
    }

    [Fact]
    public void KnowsWhenEachDeviceWasLastSentToAndReceivedFrom()
    {
        static DateTimeOffset At(int minutes) => Start.AddMinutes(minutes);
        _log.Add(Entry("1", at: At(1)));
        _log.Add(Entry("2", direction: ActivityDirection.Received, at: At(2)));
        _log.Add(Entry("3", status: ActivityStatus.Failed, at: At(3), detail: "Why."));
        _log.Add(Entry("4", Phone, at: At(4)));
        _log.Add(Entry("5", status: ActivityStatus.Cancelled, at: At(5)));

        var times = _log.TimesFor(Mac);
        Assert.Equal(At(1), times.LastSentAt);
        Assert.Equal(At(2), times.LastReceivedAt);
        Assert.Equal((At(3), "Why."), (times.LastFailedAt, times.LastFailure));
        Assert.Equal(At(4), _log.TimesFor(Phone).LastSentAt);

        // A send that goes through settles the earlier failure.
        _log.Add(Entry("6", at: At(6)));
        Assert.Null(_log.TimesFor(Mac).LastFailedAt);
        Assert.Equal(At(6), _log.TimesFor(Mac).LastSentAt);
    }

    /// <summary>"Offline · last seen 12:20" next to "Sent 2:10" would make no sense.</summary>
    [Fact]
    public void ADeviceThatTookOrSentSomethingWasSeenThen()
    {
        static DateTimeOffset At(int minutes) => Start.AddMinutes(minutes);
        _log.NoteSeen(Mac, At(1));
        _log.Add(Entry("sent", at: At(5)));
        Assert.Equal(At(5), _log.TimesFor(Mac).LastSeenAt);
        _log.Add(Entry("received", direction: ActivityDirection.Received, at: At(6)));
        Assert.Equal(At(6), _log.TimesFor(Mac).LastSeenAt);
        // Nobody answered these.
        _log.Add(Entry("failed", status: ActivityStatus.Failed, at: At(7)));
        _log.Add(Entry("unconfirmed", status: ActivityStatus.Unconfirmed, at: At(8)));
        Assert.Equal(At(6), _log.TimesFor(Mac).LastSeenAt);
        // One that ended before the device was last seen changes nothing.
        _log.NoteSeen(Mac, At(10));
        _log.Add(Entry("earlier", at: At(9)));
        Assert.Equal(At(10), _log.TimesFor(Mac).LastSeenAt);
    }

    [Fact]
    public void ClearingTheListKeepsTheTimesAndWhatIsStillRunning()
    {
        _log.Add(Entry("done"));
        _log.Add(Entry("running", status: ActivityStatus.InProgress));
        _log.ClearFinished();
        Assert.Equal(["running"], _log.Entries.Select(entry => entry.Id));
        Assert.Equal(Start, _log.TimesFor(Mac).LastSentAt);
    }

    [Fact]
    public void SurvivesARestartWithoutWhatWasStillRunning()
    {
        _log.Add(Entry("file", kind: ActivityKind.File, fileName: "a.pdf", status: ActivityStatus.Failed, detail: "Why."));
        _log.Add(Entry("running", status: ActivityStatus.InProgress));
        _log.NoteSeen(Phone, Start);

        var restored = new DeviceActivityLog();
        restored.Restore(_log.ToJson(), Start);
        var file = Assert.Single(restored.Entries);
        Assert.Equal(("a.pdf", "Why.", Start), (file.Title, file.Detail, file.Time));
        Assert.Equal("Why.", restored.TimesFor(Mac).LastFailure);
        Assert.Equal(Start, restored.TimesFor(Phone).LastSeenAt);
    }

    [Fact]
    public void SkipsSavedEntriesItCannotRead()
    {
        _log.Add(Entry("good"));
        var json = JsonNode.Parse(_log.ToJson())!.AsObject();
        json["entries"]!.AsArray().Insert(0, new JsonObject { ["id"] = "bad", ["status"] = "unheard of" });
        json["devices"] = new JsonObject { [Mac.ToString()] = 7 };
        var restored = new DeviceActivityLog();
        restored.Restore(json.ToJsonString(), Start);
        Assert.Equal(["good"], restored.Entries.Select(entry => entry.Id));
        restored.Restore("nonsense", Start);
        Assert.Empty(restored.Entries);
        restored.Restore("null", Start);
        Assert.Empty(restored.Entries);
    }

    [Fact]
    public void ForgetsUnpairedDevices()
    {
        _log.Add(Entry("1"));
        _log.Add(Entry("2", Phone));
        _log.Retain(new HashSet<Guid> { Phone });
        Assert.Equal(["2"], _log.Entries.Select(entry => entry.Id));
        Assert.True(_log.TimesFor(Mac).IsEmpty);
    }
}
