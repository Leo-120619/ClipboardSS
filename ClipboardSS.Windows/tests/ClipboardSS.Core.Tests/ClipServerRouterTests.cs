using System.Text;
using System.Text.Json;
using ClipboardSS.Core.Crypto;
using ClipboardSS.Core.Json;
using ClipboardSS.Core.Models;
using ClipboardSS.Core.Protocol;
using ClipboardSS.Core.Sync;

namespace ClipboardSS.Core.Tests;

public sealed class ClipServerRouterTests
{
    private static readonly DeviceIdentity Identity = new(
        Guid.Parse("8fb5790c-4533-47bb-90af-827291247fe1"),
        "Windows");

    [Fact]
    public async Task IdentityRouteReturnsCanonicalJson()
    {
        var router = new ClipServerRouter(Identity, new FakeBackend());

        var response = await router.RouteAsync(
            Request("GET", "/v1/id"),
            "192.168.0.2",
            TestContext.Current.CancellationToken);

        Assert.Equal(200, response.StatusCode);
        Assert.Equal(
            "{\"deviceId\":\"8fb5790c-4533-47bb-90af-827291247fe1\",\"deviceName\":\"Windows\",\"v\":2}",
            System.Text.Encoding.UTF8.GetString(response.Body));
    }

    [Fact]
    public async Task ClipRouteRejectsUnpairedAndReportsOkOrDuplicate()
    {
        var backend = new FakeBackend();
        var router = new ClipServerRouter(Identity, backend);
        var sourceId = Guid.NewGuid();
        var payload = TextPayload("hello");
        var key = Enumerable.Repeat((byte)7, 32).ToArray();
        var envelope = EnvelopeCrypto.Seal(payload, EnvelopePurpose.Clip, sourceId, Identity.Id, key);
        var request = Request(
            "POST",
            "/v1/clip",
            JsonSerializer.SerializeToUtf8Bytes(envelope, WireJson.Options));

        Assert.Equal(
            401,
            (await router.RouteAsync(request, "host", TestContext.Current.CancellationToken)).StatusCode);

        backend.Keys[sourceId] = key;
        var added = await router.RouteAsync(request, "host", TestContext.Current.CancellationToken);
        Assert.Equal("{\"status\":\"ok\"}", System.Text.Encoding.UTF8.GetString(added.Body));

        // Same clip under a fresh nonce (resending the same envelope would be a replay).
        backend.ReceiveStatus = ReceiveStatus.Duplicate;
        var resealed = Request(
            "POST",
            "/v1/clip",
            JsonSerializer.SerializeToUtf8Bytes(
                EnvelopeCrypto.Seal(payload, EnvelopePurpose.Clip, sourceId, Identity.Id, key), WireJson.Options));
        var duplicate = await router.RouteAsync(resealed, "host", TestContext.Current.CancellationToken);
        Assert.Equal("{\"status\":\"duplicate\"}", System.Text.Encoding.UTF8.GetString(duplicate.Body));
    }

    [Theory]
    [InlineData("/v1/clip")]
    [InlineData("/v1/file/offer")]
    public async Task ContentRoutesRejectDisconnectedSources(string path)
    {
        var backend = new FakeBackend { Connected = false };
        var router = new ClipServerRouter(Identity, backend);
        var sourceId = Guid.NewGuid();
        var key = Enumerable.Repeat((byte)7, 32).ToArray();
        backend.Keys[sourceId] = key;
        var payload = path == "/v1/clip"
            ? EnvelopeCrypto.Seal(TextPayload("hello"), EnvelopePurpose.Clip, sourceId, Identity.Id, key)
            : EnvelopeCrypto.SealJson(
                new FileOfferPayload(
                    "transfer", "test.txt", 4, "text/plain", "hash", 4, 1,
                    DateTimeOffset.FromUnixTimeSeconds(1_700_000_000), "Mac"),
                EnvelopePurpose.FileOffer,
                sourceId,
                Identity.Id,
                key);

        var response = await router.RouteAsync(
            Request("POST", path, JsonSerializer.SerializeToUtf8Bytes(payload, WireJson.Options)),
            "host",
            TestContext.Current.CancellationToken);

        Assert.Equal(401, response.StatusCode);
    }

    [Theory]
    [InlineData("/v1/ping")]
    [InlineData("/v1/clip")]
    [InlineData("/v1/file/offer")]
    [InlineData("/v1/file/chunk")]
    [InlineData("/v1/file/finish")]
    [InlineData("/v1/file/cancel")]
    [InlineData("/v1/pair/start")]
    [InlineData("/v1/pair/reveal")]
    [InlineData("/v1/pair/confirm")]
    public async Task OnlyPostReachesTheseRoutes(string path)
    {
        var router = new ClipServerRouter(Identity, new FakeBackend());
        foreach (var method in new[] { "GET", "PUT", "OPTIONS" })
        {
            var response = await router.RouteAsync(Request(method, path), "host", TestContext.Current.CancellationToken);
            Assert.Equal(404, response.StatusCode);
        }
    }

    [Fact]
    public async Task ReportsContactFromADeviceOnlyOnceItProvedItself()
    {
        var backend = new FakeBackend();
        var router = new ClipServerRouter(Identity, backend);
        var sourceId = Guid.NewGuid();
        var key = Enumerable.Repeat((byte)7, 32).ToArray();
        backend.Keys[sourceId] = key;
        async Task Post(string path, ClipEnvelope envelope) => await router.RouteAsync(
            Request("POST", path, JsonSerializer.SerializeToUtf8Bytes(envelope, WireJson.Options)),
            "192.168.0.9",
            TestContext.Current.CancellationToken);
        ClipEnvelope Seal<T>(T payload, EnvelopePurpose purpose) =>
            EnvelopeCrypto.SealJson(payload, purpose, sourceId, Identity.Id, key);

        var forged = EnvelopeCrypto.SealJson(new PingPayload(), EnvelopePurpose.Ping, sourceId, Identity.Id, new byte[32]);
        await Post("/v1/ping", forged);
        await Post("/v1/clip", forged);
        await Post("/v1/file/finish", forged);
        Assert.Empty(backend.Contacts);

        var ping = Seal(new PingPayload(), EnvelopePurpose.Ping);
        await Post("/v1/ping", ping);
        await Post("/v1/ping", ping); // A replay proves nothing.
        Assert.Equal([(sourceId, "192.168.0.9")], backend.Contacts);

        await Post("/v1/clip", EnvelopeCrypto.Seal(TextPayload("hello"), EnvelopePurpose.Clip, sourceId, Identity.Id, key));
        await Post("/v1/file/finish", Seal(new FileFinishPayload("transfer"), EnvelopePurpose.FileFinish));
        await Post("/v1/file/cancel", Seal(new FileCancelPayload("transfer"), EnvelopePurpose.FileCancel));
        Assert.Equal(4, backend.Contacts.Count);
        Assert.Equal(sourceId, backend.ClipSource);
    }

    [Fact]
    public async Task PairRoutesUseExpectedStatusesAndCaptureRemoteHost()
    {
        var backend = new FakeBackend();
        var router = new ClipServerRouter(Identity, backend);
        var start = new PairStartRequest(Guid.NewGuid(), "Mac", Convert.ToBase64String(new byte[32]));

        var response = await router.RouteAsync(
            Request("POST", "/v1/pair/start", JsonSerializer.SerializeToUtf8Bytes(start, WireJson.Options)),
            "192.168.0.9",
            TestContext.Current.CancellationToken);
        Assert.Equal(200, response.StatusCode);
        Assert.Equal("192.168.0.9", backend.RemoteHost);

        backend.ConfirmResult = PairConfirmOutcome.Rejected;
        var confirm = new PairConfirmRequest(start.DeviceId, Convert.ToBase64String(new byte[32]));
        response = await router.RouteAsync(
            Request("POST", "/v1/pair/confirm", JsonSerializer.SerializeToUtf8Bytes(confirm, WireJson.Options)),
            "192.168.0.9",
            TestContext.Current.CancellationToken);
        Assert.Equal(401, response.StatusCode);

        backend.ConfirmResult = PairConfirmOutcome.AlreadyPaired;
        response = await router.RouteAsync(
            Request("POST", "/v1/pair/confirm", JsonSerializer.SerializeToUtf8Bytes(confirm, WireJson.Options)),
            "192.168.0.9",
            TestContext.Current.CancellationToken);
        Assert.Equal(409, response.StatusCode);
        Assert.Equal("{\"status\":\"alreadyPaired\"}", Encoding.UTF8.GetString(response.Body));

        backend.ConfirmResult = PairConfirmOutcome.TimedOut;
        response = await router.RouteAsync(
            Request("POST", "/v1/pair/confirm", JsonSerializer.SerializeToUtf8Bytes(confirm, WireJson.Options)),
            "192.168.0.9",
            TestContext.Current.CancellationToken);
        Assert.Equal(408, response.StatusCode);
        Assert.Equal("{\"status\":\"timeout\"}", Encoding.UTF8.GetString(response.Body));

        var reveal = new PairRevealRequest(start.DeviceId, Convert.ToBase64String(new byte[32]), Convert.ToBase64String(new byte[16]));
        foreach (var (outcome, status) in new[] { (PairRevealOutcome.Ok, 200), (PairRevealOutcome.Rejected, 401), (PairRevealOutcome.Invalid, 400) })
        {
            backend.RevealResult = outcome;
            response = await router.RouteAsync(
                Request("POST", "/v1/pair/reveal", JsonSerializer.SerializeToUtf8Bytes(reveal, WireJson.Options)),
                "192.168.0.9",
                TestContext.Current.CancellationToken);
            Assert.Equal(status, response.StatusCode);
        }

        backend.RejectPairStart = true;
        response = await router.RouteAsync(
            Request("POST", "/v1/pair/start", JsonSerializer.SerializeToUtf8Bytes(start, WireJson.Options)),
            "192.168.0.9",
            TestContext.Current.CancellationToken);
        Assert.Equal(403, response.StatusCode);
    }

    [Theory]
    [InlineData("Android Device", "Android Device")]
    [InlineData("Leonardo’s MacBook", "Leonardo's MacBook")]
    [InlineData("Café ☕", "Caf ")]
    [InlineData("客厅 电脑", "Windows PC")]
    public void BonjourTxtSanitizerMatchesMac(string input, string expected) =>
        Assert.Equal(expected, ClipServerRouter.BonjourSafeTxtValue(input));

    private static HttpRequest Request(string method, string path, byte[]? body = null) =>
        new(method, path, new Dictionary<string, string>(), body ?? []);

    private static ClipPayload TextPayload(string text) => new()
    {
        Id = Guid.NewGuid(),
        Type = ClipType.Text,
        CreatedAt = DateTimeOffset.FromUnixTimeSeconds(1_700_000_000),
        Text = text,
        PreviewText = text,
        ContentHash = ContentHasher.TextHash(text),
        SourceDeviceName = "Mac",
    };

    private sealed class FakeBackend : IClipServerBackend
    {
        public Dictionary<Guid, byte[]> Keys { get; } = [];
        public ReceiveStatus ReceiveStatus { get; set; } = ReceiveStatus.Added;
        public string? RemoteHost { get; private set; }
        public PairConfirmOutcome ConfirmResult { get; set; } = PairConfirmOutcome.Paired;
        public PairRevealOutcome RevealResult { get; set; } = PairRevealOutcome.Ok;
        public bool RejectPairStart { get; set; }
        public bool Connected { get; set; } = true;
        public byte[]? GetPairKey(Guid deviceId) => Keys.GetValueOrDefault(deviceId);
        public bool IsConnected(Guid deviceId) => Connected;
        public List<(Guid DeviceId, string RemoteHost)> Contacts { get; } = [];
        public void NoteContact(Guid deviceId, string remoteHost) => Contacts.Add((deviceId, remoteHost));
        public Guid? ClipSource { get; private set; }
        public ReceiveResult Receive(ClipPayload payload, Guid sourceDeviceId, DateTimeOffset sentAt)
        {
            ClipSource = sourceDeviceId;
            return new(ReceiveStatus, null);
        }

        public Task<PairStartResponse> HandlePairStartAsync(
            PairStartRequest request,
            string remoteHost,
            CancellationToken cancellationToken)
        {
            if (RejectPairStart) throw new InvalidOperationException("Not hosting.");
            RemoteHost = remoteHost;
            return Task.FromResult(new PairStartResponse(
                Identity.Id,
                Identity.Name,
                Convert.ToBase64String(new byte[32])));
        }

        public Task<PairRevealOutcome> HandlePairRevealAsync(
            PairRevealRequest request,
            CancellationToken cancellationToken) => Task.FromResult(RevealResult);

        public Task<PairConfirmOutcome> HandlePairConfirmAsync(
            PairConfirmRequest request,
            CancellationToken cancellationToken) => Task.FromResult(ConfirmResult);
    }
}
