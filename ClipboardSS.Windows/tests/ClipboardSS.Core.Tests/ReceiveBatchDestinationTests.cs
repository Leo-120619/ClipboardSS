using ClipboardSS.Core.Sync;

namespace ClipboardSS.Core.Tests;

public sealed class ReceiveBatchDestinationTests
{
    private readonly DateTimeOffset _start = DateTimeOffset.UnixEpoch.AddDays(10_000);
    private readonly ReceiveBatchDestination _batch = new();

    private string Answer(int second) => _batch.TryGet(_start.AddSeconds(second), out var folder) ? folder ?? "stay" : "ask";

    [Fact]
    public void TheFilesOfOneShareGetOneAnswer()
    {
        Assert.Equal("ask", Answer(0));
        _batch.Record("Pictures", _start);
        // Three files, 50 seconds apart: still one share.
        Assert.Equal(["Pictures", "Pictures"], [Answer(50), Answer(100)]);
        // Something else, later on.
        Assert.Equal(["ask", "ask"], [Answer(161), Answer(162)]);
    }

    [Fact]
    public void AQuestionThatWasDismissedDoesNotComeBackForTheRest()
    {
        _batch.Record(null, _start);
        Assert.Equal("stay", Answer(1));
    }
}
