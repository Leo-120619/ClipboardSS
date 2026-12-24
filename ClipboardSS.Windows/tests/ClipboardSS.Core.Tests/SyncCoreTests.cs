using System.Text.Json;
using ClipboardSS.Core.Crypto;
using ClipboardSS.Core.Json;
using System.Text;
using ClipboardSS.Core.Models;
using ClipboardSS.Core.Protocol;
using ClipboardSS.Core.Storage;
using ClipboardSS.Core.Sync;

namespace ClipboardSS.Core.Tests;

public sealed class SyncCoreTests
{
    [Fact]
    public void ClipboardMonitorDebouncesChangeCountAndPrefersImages()
    {
        using var directory = new TemporaryDirectory();
        var pasteboard = new FakePasteboard
        {
            ChangeCount = 1,
            Snapshot = new ClipboardSnapshot("text", [1, 2, 3]),
        };
        var store = new ClipStore(directory.Path);
        var monitor = new ClipboardMonitor(pasteboard, store);

        Assert.Equal(ClipType.Image, monitor.Poll()?.Type);
        Assert.Null(monitor.Poll());
        Assert.Equal(ClipType.Image, Assert.Single(store.Items).Type);

        pasteboard.Copy("two");
        Assert.Equal("two", monitor.Poll()?.Text);
        Assert.Equal([ClipType.Text, ClipType.Image], store.Items.Select(item => item.Type));

        // Marked private by the app it was copied in, or a file.
        pasteboard.Copy(null);
        Assert.Null(monitor.Poll());
    }

    [Fact]
    public void WhatTheAppItselfPutsOnTheClipboardIsNoCopy()
    {
        using var directory = new TemporaryDirectory();
        var pasteboard = new FakePasteboard();
        var store = new ClipStore(directory.Path);
        var monitor = new ClipboardMonitor(pasteboard, store);
        var receiver = new ClipReceiver(store, pasteboard, monitor);
        var writer = new ClipboardWriter(pasteboard, store, monitor);

        // The clipboard holds pictures as PNG, whatever they were received as.
        pasteboard.ImageOnClipboard = [.. OnePixelPng, 0];
        receiver.Receive(new ClipPayload
        {
            Id = Guid.NewGuid(),
            Type = ClipType.Image,
            CreatedAt = DateTimeOffset.UtcNow,
            ImageBase64 = Convert.ToBase64String(OnePixelPng),
            PreviewText = "",
            ContentHash = "photo",
            SourceDeviceName = "Phone",
        }, Phone, DateTimeOffset.UtcNow);
        Assert.Null(monitor.Poll());
        Assert.Single(store.Items);

        // What was copied before is a copy again.
        pasteboard.Copy("mine");
        Assert.Equal("mine", monitor.Poll()?.Text);
        receiver.Receive(TextPayload("theirs"), Phone, DateTimeOffset.UtcNow);
        Assert.Null(monitor.Poll());
        pasteboard.Copy("mine");
        Assert.Equal("mine", monitor.Poll()?.Text);

        writer.Copy(store.Items.Single(item => item.Text == "theirs"));
        Assert.Null(monitor.Poll());
        pasteboard.Copy("mine");
        Assert.Equal("mine", monitor.Poll()?.Text);
    }

    [Fact]
    public void TheSameContentAgainAtOnceIsTheSameCopy()
    {
        using var directory = new TemporaryDirectory();
        var now = DateTimeOffset.UtcNow;
        var pasteboard = new FakePasteboard();
        var store = new ClipStore(directory.Path);
        var monitor = new ClipboardMonitor(pasteboard, store, () => now);
        var receiver = new ClipReceiver(store, pasteboard, monitor);

        pasteboard.Copy("hello");
        Assert.NotNull(monitor.Poll());
        // The app adds another format, which counts as a change.
        now += TimeSpan.FromSeconds(1);
        pasteboard.Copy("hello");
        Assert.Null(monitor.Poll());
        now += TimeSpan.FromSeconds(3);
        pasteboard.Copy("hello");
        Assert.Equal("hello", monitor.Poll()?.Text);

        // Some tools write back every text without its formatting.
        receiver.Receive(TextPayload("theirs"), Phone, now);
        pasteboard.Copy("theirs");
        Assert.Null(monitor.Poll());
    }

    [Fact]
    public void ClipboardWriterCopiesDataMarksMruAndReportsMissingImage()
    {
        using var directory = new TemporaryDirectory();
        var store = new ClipStore(directory.Path);
        var text = store.AddText("hello");
        var image = store.AddImageData([1, 2, 3], "png");
        var pasteboard = new FakePasteboard();
        var writer = new ClipboardWriter(pasteboard, store);

        writer.Copy(text);
        Assert.Equal("hello", pasteboard.LastText);
        Assert.Equal(text.Id, store.Items[0].Id);
        Assert.NotNull(store.Items[0].LastCopiedAt);

        File.Delete(image.ResolveImagePath(directory.Path));
        var clears = pasteboard.ClearCount;
        Assert.Throws<ClipboardWriterException>(() => writer.Copy(image));
        // What was on the clipboard is still there.
        Assert.Equal(clears, pasteboard.ClearCount);
    }

    [Fact]
    public void ReceiverWritesClipboardAndReportsContentDuplicate()
    {
        using var directory = new TemporaryDirectory();
        var store = new ClipStore(directory.Path);
        var pasteboard = new FakePasteboard();
        var receiver = new ClipReceiver(store, pasteboard);
        var payload = TextPayload("hello net");

        var first = receiver.Receive(payload, Phone, DateTimeOffset.UtcNow);
        var second = receiver.Receive(payload with { Id = Guid.NewGuid() }, Phone, DateTimeOffset.UtcNow);

        Assert.Equal(ReceiveStatus.Added, first.Status);
        Assert.Equal(ReceiveStatus.Duplicate, second.Status);
        Assert.Single(store.Items);
        Assert.Equal("hello net", pasteboard.LastText);
    }

    [Fact]
    public void AClipThatTheNextOneOvertookIsListedButDoesNotReplaceItOnTheClipboard()
    {
        using var directory = new TemporaryDirectory();
        var store = new ClipStore(directory.Path);
        var pasteboard = new FakePasteboard();
        var receiver = new ClipReceiver(store, pasteboard);
        var copiedAt = DateTimeOffset.UtcNow;

        receiver.Receive(TextPayload("copied second"), Phone, copiedAt.AddSeconds(2));
        receiver.Receive(TextPayload("copied first"), Phone, copiedAt);
        Assert.Equal("copied second", pasteboard.LastText);
        Assert.Equal(["copied first", "copied second"], store.Items.Select(item => item.Text));

        // Another device has an order, and a clock, of its own.
        receiver.Receive(TextPayload("from the Mac"), Guid.NewGuid(), copiedAt.AddSeconds(1));
        Assert.Equal("from the Mac", pasteboard.LastText);
        // The phone's clock was set back: that is no delay on the way.
        receiver.Receive(TextPayload("after the change"), Phone, copiedAt.AddMinutes(-1));
        Assert.Equal("after the change", pasteboard.LastText);
    }

    [Fact]
    public void AClipThatTakesThePlaceOfAnOlderOneIsNoDuplicate()
    {
        using var directory = new TemporaryDirectory();
        var receiver = new ClipReceiver(new ClipStore(directory.Path, maxUnpinnedClips: 1), new FakePasteboard());

        Assert.Equal(ReceiveStatus.Added, receiver.Receive(TextPayload("one"), Phone, DateTimeOffset.UtcNow).Status);
        Assert.Equal(ReceiveStatus.Added, receiver.Receive(TextPayload("two"), Phone, DateTimeOffset.UtcNow).Status);
    }

    [Fact]
    public void Receive_UndecodableImage_IsRejectedAndNotStored()
    {
        using var directory = new TemporaryDirectory();
        var store = new ClipStore(directory.Path);
        var pasteboard = new FakePasteboard();
        var receiver = new ClipReceiver(store, pasteboard);
        var garbage = new byte[32];
        new Random(20261110).NextBytes(garbage);
        byte[] imageData = [0x89, 0x50, 0x4e, 0x47, .. garbage];
        var payload = new ClipPayload
        {
            Id = Guid.NewGuid(),
            Type = ClipType.Image,
            CreatedAt = DateTimeOffset.UtcNow,
            ImageBase64 = Convert.ToBase64String(imageData),
            ImageExtension = "png",
            PreviewText = "Image",
            ContentHash = "ignored-by-receiver",
            SourceDeviceName = "Phone",
        };

        Assert.Throws<InvalidDataException>(() => receiver.Receive(payload, Phone, DateTimeOffset.UtcNow));

        Assert.Empty(store.Items);
        Assert.Empty(Directory.GetFiles(System.IO.Path.Combine(directory.Path, "Images")));
        Assert.Equal(0, pasteboard.ClearCount);
        Assert.Null(pasteboard.LastImageData);
    }

    [Fact]
    public void Receive_ValidPngImage_IsStoredAndWrittenToPasteboard()
    {
        using var directory = new TemporaryDirectory();
        var store = new ClipStore(directory.Path);
        var pasteboard = new FakePasteboard();
        var receiver = new ClipReceiver(store, pasteboard);
        var payload = new ClipPayload
        {
            Id = Guid.NewGuid(),
            Type = ClipType.Image,
            CreatedAt = DateTimeOffset.UtcNow,
            ImageBase64 = Convert.ToBase64String(OnePixelPng),
            ImageExtension = "PNG",
            PreviewText = "Image",
            ContentHash = "ignored-by-receiver",
            SourceDeviceName = "Phone",
        };

        var result = receiver.Receive(payload, Phone, DateTimeOffset.UtcNow);

        Assert.Equal(ReceiveStatus.Added, result.Status);
        Assert.EndsWith(".png", store.Items[0].ImagePath);
        Assert.Equal(OnePixelPng, pasteboard.LastImageData);
    }

    [Theory]
    [InlineData(new byte[] { 0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10 })]
    [InlineData(new byte[] { 0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 1, 0 })]
    [InlineData(new byte[] { 0x42, 0x4D, 0, 0, 0, 0 })]
    [InlineData(new byte[] { 0x49, 0x49, 0x2A, 0x00, 8, 0 })]
    [InlineData(new byte[] { 0x4D, 0x4D, 0x00, 0x2A, 0, 8 })]
    [InlineData(new byte[] { 0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50 })]
    public void MagicNumberImageValidator_AcceptsKnownSignatures(byte[] data)
    {
        Assert.True(new MagicNumberImageValidator().IsValidImage(data));
    }

    [Theory]
    [InlineData(new byte[] { })]
    [InlineData(new byte[] { 0x89, 0x50, 0x4E, 0x47 })]
    [InlineData(new byte[] { 0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x41, 0x56, 0x45 })]
    [InlineData(new byte[] { 0x4D, 0x5A, 0x90, 0x00 })]
    public void MagicNumberImageValidator_RejectsUnknownOrTruncatedData(byte[] data)
    {
        Assert.False(new MagicNumberImageValidator().IsValidImage(data));
    }

    [Fact]
    public void PairedDeviceStorePersistsOptionalHostAndLegacyRecord()
    {
        using var directory = new TemporaryDirectory();
        var path = System.IO.Path.Combine(directory.Path, "paired-devices.json");
        var legacyId = Guid.NewGuid();
        File.WriteAllText(path, $"[{{\"id\":\"{legacyId:D}\",\"name\":\"Old\"}}]");
        var keys = new InMemoryPairKeyStorage();
        var store = new PairedDeviceStore(path, keys);

        Assert.Null(store.Devices[0].Host);
        Assert.True(store.Devices[0].Connected);
        var device = new PairedDevice(Guid.NewGuid(), "Mac", "192.168.0.4");
        store.AddDevice(device, Enumerable.Repeat((byte)7, 32).ToArray());
        store.SetConnected(device.Id, false);
        store.AddDevice(device with { Name = "Mac renamed" }, Enumerable.Repeat((byte)8, 32).ToArray());
        store.UpdateHost(device.Id, "192.168.0.42");

        var reopened = new PairedDeviceStore(path, keys);
        Assert.Contains(reopened.Devices, item => item.Host == "192.168.0.42");
        Assert.False(reopened.IsConnected(device.Id));
        Assert.Equal("Mac renamed", reopened.Devices.Single(item => item.Id == device.Id).Name);
    }

    [Fact]
    public async Task SenderFiltersSelfAndUnpairedPeersAndChecksHttpStatus()
    {
        using var directory = new TemporaryDirectory();
        var myId = Guid.NewGuid();
        var pairedId = Guid.NewGuid();
        var unpairedId = Guid.NewGuid();
        var pairedStore = new PairedDeviceStore(
            System.IO.Path.Combine(directory.Path, "paired.json"),
            new InMemoryPairKeyStorage());
        pairedStore.AddDevice(
            new PairedDevice(pairedId, "Phone"),
            Enumerable.Repeat((byte)9, 32).ToArray());
        var transport = new FakePeerTransport();
        var sender = new ClipSender(
            new DeviceIdentity(myId, "Windows"),
            pairedStore,
            transport,
            directory.Path);
        var clip = new ClipStore(directory.Path).AddText("broadcast");

        var result = await sender.BroadcastAsync(clip, [
            new Peer(myId, "Self", "10.0.0.2", 51888),
            new Peer(pairedId, "Phone", "10.0.0.3", 51888),
            new Peer(unpairedId, "Other", "10.0.0.4", 51888),
        ], TestContext.Current.CancellationToken);

        Assert.Equal([new ClipDelivery(pairedId, "Phone", ClipDeliveryOutcome.Delivered)], result);
        Assert.Single(transport.Requests);
        Assert.Equal("/v1/clip", HttpCodec.ParseRequest(transport.Requests[0].Data).Path);

        transport.Response = HttpCodec.EncodeResponse(new HttpResponse(401, new Dictionary<string, string>(), []));
        result = await sender.BroadcastAsync(
            clip,
            [new Peer(pairedId, "Phone", "10.0.0.3", 51888)],
            TestContext.Current.CancellationToken);
        Assert.Equal([new ClipDelivery(pairedId, "Phone", ClipDeliveryOutcome.Refused, "HTTP 401")], result);

        // Too large, not a readable image, or an error there: the device was reached.
        foreach (var status in new[] { 413, 400, 500 })
        {
            transport.Response = HttpCodec.EncodeResponse(
                new HttpResponse(status, new Dictionary<string, string>(), "Bad Request"u8.ToArray()));
            result = await sender.BroadcastAsync(
                clip,
                [new Peer(pairedId, "Phone", "10.0.0.3", 51888)],
                TestContext.Current.CancellationToken);
            Assert.Equal([new ClipDelivery(pairedId, "Phone", ClipDeliveryOutcome.Rejected, $"HTTP {status}")], result);
            Assert.Equal("Not sent to Phone. It could not be saved there.", ClipDelivery.Message(result));
        }

        transport.TimeOutPaths.Add("/v1/clip");
        result = await sender.BroadcastAsync(
            clip,
            [new Peer(pairedId, "Phone", "10.0.0.3", 51888)],
            TestContext.Current.CancellationToken);
        Assert.Equal([new ClipDelivery(pairedId, "Phone", ClipDeliveryOutcome.Unreachable, "timed out")], result);
    }

    [Fact]
    public async Task OnePairingThatCannotBeReadDoesNotKeepAClipFromTheOthers()
    {
        using var directory = new TemporaryDirectory();
        var (broken, phone) = (Guid.NewGuid(), Guid.NewGuid());
        var keys = new InMemoryPairKeyStorage();
        var pairedStore = new PairedDeviceStore(System.IO.Path.Combine(directory.Path, "paired.json"), keys);
        foreach (var id in new[] { broken, phone })
            pairedStore.AddDevice(new PairedDevice(id, "Phone"), Enumerable.Repeat((byte)9, 32).ToArray());
        keys.Unreadable = broken;
        var sender = new ClipSender(new DeviceIdentity(Guid.NewGuid(), "Windows"), pairedStore, new FakePeerTransport(), directory.Path);

        var result = await sender.BroadcastAsync(
            new ClipStore(directory.Path).AddText("hello"),
            [new Peer(broken, "Old phone", "10.0.0.2", 51888), new Peer(phone, "Phone", "10.0.0.3", 51888)],
            TestContext.Current.CancellationToken);

        Assert.Equal([new ClipDelivery(phone, "Phone", ClipDeliveryOutcome.Delivered)], result);
    }

    [Fact]
    public async Task SenderSealsForRecipientAndSkipsPeersThatNeedAnUpdate()
    {
        using var directory = new TemporaryDirectory();
        var myId = Guid.NewGuid();
        var currentId = Guid.NewGuid();
        var outdatedId = Guid.NewGuid();
        var key = Enumerable.Repeat((byte)9, 32).ToArray();
        var pairedStore = new PairedDeviceStore(
            System.IO.Path.Combine(directory.Path, "paired.json"),
            new InMemoryPairKeyStorage());
        pairedStore.AddDevice(new PairedDevice(currentId, "Phone"), key);
        pairedStore.AddDevice(new PairedDevice(outdatedId, "Old"), key);
        var transport = new FakePeerTransport();
        var sender = new ClipSender(new DeviceIdentity(myId, "Windows"), pairedStore, transport, directory.Path);
        var clip = new ClipStore(directory.Path).AddText("hi");

        var result = await sender.BroadcastAsync(clip, [
            new Peer(currentId, "Phone", "10.0.0.3", 51888),
            new Peer(outdatedId, "Old", "10.0.0.4", 51888, ProtocolVersion: 1),
        ], TestContext.Current.CancellationToken);

        Assert.Equal([ClipDeliveryOutcome.Delivered, ClipDeliveryOutcome.NeedsUpdate], result.Select(delivery => delivery.Outcome));
        var request = HttpCodec.ParseRequest(Assert.Single(transport.Requests).Data);
        var envelope = JsonSerializer.Deserialize<ClipEnvelope>(request.Body, WireJson.Options)!;
        Assert.Equal(2, envelope.V);
        Assert.Equal("hi", EnvelopeCrypto.Open(envelope, EnvelopePurpose.Clip, currentId, key).Text);

        transport.Response = HttpCodec.EncodeResponse(new HttpResponse(426, new Dictionary<string, string>(), []));
        result = await sender.BroadcastAsync(
            clip, [new Peer(currentId, "Phone", "10.0.0.3", 51888)], TestContext.Current.CancellationToken);
        Assert.Equal(ClipDeliveryOutcome.NeedsUpdate, Assert.Single(result).Outcome);
    }

    [Fact]
    public async Task AClipThatNoDeviceWouldTakeInIsNotSent()
    {
        using var directory = new TemporaryDirectory();
        var pairedStore = new PairedDeviceStore(
            System.IO.Path.Combine(directory.Path, "paired.json"),
            new InMemoryPairKeyStorage());
        var peerId = Guid.NewGuid();
        pairedStore.AddDevice(new PairedDevice(peerId, "Phone"), Enumerable.Repeat((byte)9, 32).ToArray());
        var transport = new FakePeerTransport();
        var sender = new ClipSender(new DeviceIdentity(Guid.NewGuid(), "Windows"), pairedStore, transport, directory.Path);
        var clip = new ClipStore(directory.Path).AddText(new string('a', HttpCodec.MaxBodySize / 4 * 3));

        var result = await sender.BroadcastAsync(
            clip, [new Peer(peerId, "Phone", "10.0.0.3", 51888)], TestContext.Current.CancellationToken);

        Assert.Equal("Not sent to Phone. The clip is too large. Send it as a file instead.", ClipDelivery.Message(result));
        Assert.Empty(transport.Requests);
    }

    [Fact]
    public void ASendIsSummedUpInWords()
    {
        static ClipDelivery To(string name, ClipDeliveryOutcome outcome) => new(Guid.NewGuid(), name, outcome);

        Assert.Equal("Sent to A.", ClipDelivery.Message([To("A", ClipDeliveryOutcome.Delivered)]));
        Assert.Equal(
            "Sent to A, B and C. Not sent to D. The clocks are out of sync. Not sent to E and F. It could not be reached.",
            ClipDelivery.Message([
                To("E", ClipDeliveryOutcome.Unreachable),
                To("A", ClipDeliveryOutcome.Delivered),
                To("B", ClipDeliveryOutcome.Delivered),
                To("D", ClipDeliveryOutcome.ClockOutOfSync),
                To("C", ClipDeliveryOutcome.Delivered),
                To("F", ClipDeliveryOutcome.Unreachable),
            ]));
    }

    [Fact]
    public async Task FileSenderRefusesOutdatedPeersAndMaps426ToNeedsUpdate()
    {
        using var directory = new TemporaryDirectory();
        var peerId = Guid.NewGuid();
        var pairedStore = new PairedDeviceStore(
            System.IO.Path.Combine(directory.Path, "paired.json"),
            new InMemoryPairKeyStorage());
        pairedStore.AddDevice(new PairedDevice(peerId, "Phone"), Enumerable.Repeat((byte)9, 32).ToArray());
        var file = System.IO.Path.Combine(directory.Path, "payload.bin");
        await File.WriteAllBytesAsync(file, [1, 2, 3], TestContext.Current.CancellationToken);
        var transport = new FakePeerTransport();
        var sender = new FileSender(new DeviceIdentity(Guid.NewGuid(), "Windows"), pairedStore, transport);

        var outdated = await Assert.ThrowsAsync<PeerNeedsUpdateException>(() => sender.SendAsync(
            file, new Peer(peerId, "Phone", "10.0.0.3", 51888, ProtocolVersion: 1),
            cancellationToken: TestContext.Current.CancellationToken));
        Assert.Equal(WireProtocol.UpdateOtherDeviceMessage, outdated.Message);
        Assert.Empty(transport.Requests);

        transport.Response = HttpCodec.EncodeResponse(new HttpResponse(426, new Dictionary<string, string>(), []));
        await Assert.ThrowsAsync<PeerNeedsUpdateException>(() => sender.SendAsync(
            file, new Peer(peerId, "Phone", "10.0.0.3", 51888),
            cancellationToken: TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task FileSenderSaysWhyAFileWasNotSent()
    {
        using var directory = new TemporaryDirectory();
        var (sender, peer, transport) = FileSenderFixture(directory);
        var file = System.IO.Path.Combine(directory.Path, "payload.bin");
        await File.WriteAllBytesAsync(file, [1, 2, 3], TestContext.Current.CancellationToken);
        async Task<string> Failure(string path)
        {
            var error = await Record.ExceptionAsync(() => sender.SendAsync(path, peer, cancellationToken: TestContext.Current.CancellationToken));
            return FileTransferFailure.Sending(Assert.IsAssignableFrom<Exception>(error), peer.Name);
        }

        Assert.Equal("The file could not be read.", await Failure(System.IO.Path.Combine(directory.Path, "missing.bin")));

        transport.Response = HttpCodec.EncodeResponse(new HttpResponse(400,
            new Dictionary<string, string>(), Encoding.UTF8.GetBytes("{\"status\":\"tooLarge\"}")));
        Assert.Equal("There is not enough free space on Phone.", await Failure(file));

        transport.TimeOutPaths.Add("/v1/file/offer");
        Assert.Equal("Phone did not answer in time. Send the file again.", await Failure(file));

        transport.TimeOutPaths.Clear();
        transport.Response = HttpCodec.EncodeResponse(new HttpResponse(410, new Dictionary<string, string>(), []));
        var cancelled = await Assert.ThrowsAsync<FileSendCancelledByReceiverException>(() =>
            sender.SendAsync(file, peer, cancellationToken: TestContext.Current.CancellationToken));
        Assert.Equal("Cancelled on Phone.", cancelled.Message);
    }

    /// <summary>The same cases are in FileTransferFailureTests.swift and file_sender_test.dart.</summary>
    [Theory]
    [InlineData(401, "paused", "Sync is paused on Mac.")]
    [InlineData(401, "unpaired", "Mac is no longer paired with this device. Unpair it here, then pair again.")]
    [InlineData(401, null, "Mac refused it: sync is paused there, or it is no longer paired with this device.")]
    [InlineData(400, "tooLarge", "There is not enough free space on Mac.")]
    [InlineData(400, "badSize", "The file changed while it was being sent. Send it again.")]
    [InlineData(422, "hashMismatch", "The file changed while it was being sent. Send it again.")]
    [InlineData(422, "error", "Mac could not save the file.")]
    [InlineData(400, "writeFailed", "Mac could not save the file.")]
    [InlineData(404, "unknown", "Mac stopped receiving the file. Send it again.")]
    [InlineData(429, null, "Mac is already receiving several files. Try again when they finish.")]
    [InlineData(503, "locked", "Paired devices are locked on Mac. Unlock them there, then send the file again.")]
    [InlineData(500, null, "Mac could not accept the file (error 500).")]
    public void ARefusedFileIsExplained(int statusCode, string? status, string expected) =>
        Assert.Equal(expected, FileTransferFailure.Refusal(statusCode, status, "Mac"));

    [Fact]
    public async Task FinishUsesExtendedTimeoutForLargeFile()
    {
        Assert.Equal(TimeSpan.FromSeconds(205), FileTransferConstants.FinishTimeout(4L * 1024 * 1024 * 1024));
        Assert.Equal(TimeSpan.FromSeconds(30), FileTransferConstants.FinishTimeout(0));
        Assert.Equal(TimeSpan.FromSeconds(31), FileTransferConstants.FinishTimeout(30L * 20 * 1024 * 1024 + 1));
        Assert.Equal(TimeSpan.FromSeconds(600), FileTransferConstants.FinishTimeout(1L << 40));

        using var directory = new TemporaryDirectory();
        var (sender, peer, transport) = FileSenderFixture(directory);
        var file = System.IO.Path.Combine(directory.Path, "payload.bin");
        await File.WriteAllBytesAsync(file, new byte[FileTransferConstants.ChunkSize + 3], TestContext.Current.CancellationToken);

        Assert.Equal(FileSendOutcome.Delivered, await sender.SendAsync(file, peer, cancellationToken: TestContext.Current.CancellationToken));

        Assert.Equal(
            [("/v1/file/offer", null), ("/v1/file/chunk", null), ("/v1/file/chunk", null),
             ("/v1/file/finish", FileTransferConstants.FinishTimeout(FileTransferConstants.ChunkSize + 3))],
            transport.Calls);
    }

    [Fact]
    public async Task SenderDoesNotCancelAfterFinishTimeout()
    {
        using var directory = new TemporaryDirectory();
        var (sender, peer, transport) = FileSenderFixture(directory);
        transport.TimeOutPaths.Add("/v1/file/finish");
        var file = System.IO.Path.Combine(directory.Path, "payload.bin");
        await File.WriteAllBytesAsync(file, [1, 2, 3], TestContext.Current.CancellationToken);
        var reports = new List<FileTransferStatus>();

        // A saved file must not be reported failed or deleted (Review Focus 4).
        var outcome = await sender.SendAsync(file, peer, new InlineProgress(p => reports.Add(p.Status)),
            TestContext.Current.CancellationToken);

        Assert.Equal(FileSendOutcome.Unconfirmed, outcome);
        Assert.Equal(["/v1/file/offer", "/v1/file/chunk", "/v1/file/finish"], transport.Calls.Select(call => call.Path));
        Assert.Equal(FileTransferStatus.Unconfirmed, reports[^1]);
    }

    private static (FileSender Sender, Peer Peer, FakePeerTransport Transport) FileSenderFixture(TemporaryDirectory directory)
    {
        var peerId = Guid.NewGuid();
        var pairedStore = new PairedDeviceStore(System.IO.Path.Combine(directory.Path, "paired.json"), new InMemoryPairKeyStorage());
        pairedStore.AddDevice(new PairedDevice(peerId, "Phone"), Enumerable.Repeat((byte)9, 32).ToArray());
        var transport = new FakePeerTransport();
        return (new FileSender(new DeviceIdentity(Guid.NewGuid(), "Windows"), pairedStore, transport),
            new Peer(peerId, "Phone", "10.0.0.3", 51888), transport);
    }

    /// <summary>Reports synchronously (<see cref="Progress{T}"/> posts to the thread pool).</summary>
    private sealed class InlineProgress(Action<FileTransferProgress> report) : IProgress<FileTransferProgress>
    {
        public void Report(FileTransferProgress value) => report(value);
    }

    [Fact]
    public async Task SendersReportStaleAnswersAsClockOutOfSyncWithThatDevice()
    {
        using var directory = new TemporaryDirectory();
        var peerId = Guid.NewGuid();
        var pairedStore = new PairedDeviceStore(
            System.IO.Path.Combine(directory.Path, "paired.json"),
            new InMemoryPairKeyStorage());
        pairedStore.AddDevice(new PairedDevice(peerId, "Phone"), Enumerable.Repeat((byte)9, 32).ToArray());
        var transport = new FakePeerTransport
        {
            Response = HttpCodec.EncodeResponse(new HttpResponse(400,
                new Dictionary<string, string> { ["Content-Type"] = "application/json" },
                Encoding.UTF8.GetBytes("{\"status\":\"stale\"}"))),
        };
        var peer = new Peer(peerId, "Phone", "10.0.0.3", 51888);

        var clipSender = new ClipSender(new DeviceIdentity(Guid.NewGuid(), "Windows"), pairedStore, transport, directory.Path);
        var clip = new ClipStore(directory.Path).AddText("hi");
        var result = await clipSender.BroadcastAsync(clip, [peer], TestContext.Current.CancellationToken);
        Assert.Equal(ClipDeliveryOutcome.ClockOutOfSync, Assert.Single(result).Outcome);

        var file = System.IO.Path.Combine(directory.Path, "payload.bin");
        await File.WriteAllBytesAsync(file, [1, 2, 3], TestContext.Current.CancellationToken);
        var fileSender = new FileSender(new DeviceIdentity(Guid.NewGuid(), "Windows"), pairedStore, transport);
        var error = await Assert.ThrowsAsync<PeerClockOutOfSyncException>(() => fileSender.SendAsync(
            file, peer, cancellationToken: TestContext.Current.CancellationToken));
        Assert.Equal("Phone", error.DeviceName);
        Assert.Equal("Clock out of sync with Phone.", error.Message);
    }

    private static readonly byte[] OnePixelPng = Convert.FromBase64String(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==");

    private static readonly Guid Phone = Guid.NewGuid();

    private static ClipPayload TextPayload(string text) => new()
    {
        Id = Guid.NewGuid(),
        Type = ClipType.Text,
        CreatedAt = DateTimeOffset.UtcNow,
        Text = text,
        PreviewText = text,
        ContentHash = "ignored-by-receiver",
        SourceDeviceName = "Phone",
    };

    private sealed class FakePasteboard : IPasteboardClient
    {
        public long ChangeCount { get; set; }
        public ClipboardSnapshot Snapshot { get; set; } = new(null, null);
        /// <summary>What a picture that is written to the clipboard is read as.</summary>
        public byte[]? ImageOnClipboard { get; set; }
        public int ClearCount { get; private set; }
        public string? LastText { get; private set; }
        public byte[]? LastImageData { get; private set; }
        public long CurrentChangeCount() => ChangeCount;
        public ClipboardSnapshot ReadSnapshot() => Snapshot;

        /// <summary>The user copies this in another app; null is something the app must not or cannot take.</summary>
        public void Copy(string? text)
        {
            ChangeCount++;
            Snapshot = new ClipboardSnapshot(text, null);
        }

        public void ClearContents()
        {
            ChangeCount++;
            ClearCount++;
            LastText = null;
            LastImageData = null;
            Snapshot = new ClipboardSnapshot(null, null);
        }

        public void WriteText(string text)
        {
            ChangeCount++;
            LastText = text;
            Snapshot = new ClipboardSnapshot(text, null);
        }

        public void WriteImageData(ReadOnlySpan<byte> data)
        {
            ChangeCount++;
            LastImageData = data.ToArray();
            Snapshot = new ClipboardSnapshot(null, ImageOnClipboard ?? LastImageData);
        }
    }

    private sealed class InMemoryPairKeyStorage : IPairKeyStorage
    {
        private readonly Dictionary<Guid, byte[]> _keys = [];
        public void StoreKey(ReadOnlySpan<byte> key, Guid deviceId) => _keys[deviceId] = key.ToArray();
        public Guid? Unreadable { get; set; }
        public byte[]? GetKey(Guid deviceId) => deviceId == Unreadable
            ? throw new IOException("The key cannot be read.")
            : _keys.GetValueOrDefault(deviceId)?.ToArray();
        public void DeleteKey(Guid deviceId) => _keys.Remove(deviceId);
    }

    private sealed class FakePeerTransport : IPeerTransport
    {
        public List<(byte[] Data, Peer Peer)> Requests { get; } = [];
        /// <summary>Path and per-request timeout of each call (null: the transport default).</summary>
        public List<(string Path, TimeSpan? Timeout)> Calls { get; } = [];
        /// <summary>Paths whose request times out instead of being answered.</summary>
        public HashSet<string> TimeOutPaths { get; } = [];
        public byte[] Response { get; set; } = HttpCodec.EncodeResponse(
            new HttpResponse(200, new Dictionary<string, string>(), Encoding.UTF8.GetBytes("OK")));

        public Task<byte[]> SendAsync(
            byte[] data,
            Peer peer,
            TimeSpan? timeout = null,
            CancellationToken cancellationToken = default)
        {
            Requests.Add((data, peer));
            var path = HttpCodec.ParseRequest(data).Path;
            Calls.Add((path, timeout));
            if (TimeOutPaths.Contains(path)) throw new TimeoutException("timed out");
            return Task.FromResult(Response);
        }
    }
}
