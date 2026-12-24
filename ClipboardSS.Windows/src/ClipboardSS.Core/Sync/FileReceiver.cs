using ClipboardSS.Core.Crypto;
using ClipboardSS.Core.Models;
using System.Text.RegularExpressions;

namespace ClipboardSS.Core.Sync;

public sealed record FileReceiveResult(int StatusCode, string Status, int? Received = null, string? SavedPath = null);

public sealed class FileReceiver : IDisposable
{
    private sealed class Session(FileOfferPayload offer, Guid sourceDeviceId, byte[] key, string path, FileStream stream, DateTimeOffset now)
    {
        public FileOfferPayload Offer { get; } = offer;
        public Guid SourceDeviceId { get; } = sourceDeviceId;
        public byte[] Key { get; } = key;
        public string Path { get; } = path;
        public FileStream Stream { get; } = stream;
        public HashSet<int> Received { get; } = [];
        public long BytesReceived { get; set; }
        public DateTimeOffset LastActivity { get; set; } = now;
        public FileTransferProgress Report(FileTransferStatus status, string? savedPath = null, string? error = null) =>
            new(Offer.TransferId, SourceDeviceId, Offer.FileName, BytesReceived, Offer.FileSize,
                FileTransferDirection.Receiving, status, savedPath, error);
    }
    private static readonly Regex TransferIdPattern = new("^[a-z0-9-]{1,64}$", RegexOptions.CultureInvariant);
    private readonly string _tempDirectory;
    private readonly Func<string> _downloadsDirectory;
    private readonly Func<DateTimeOffset> _clock;
    private readonly Dictionary<string, Session> _sessions = new(StringComparer.Ordinal);
    /// <summary>Cancelled transfer id → when it was cancelled; pruned after <see cref="FileTransferConstants.CancelledRetention"/>.</summary>
    private readonly Dictionary<string, DateTimeOffset> _cancelled = new(StringComparer.Ordinal);
    private readonly Func<long> _freeSpace;
    private readonly Func<FileStream, long, byte[], CancellationToken, Task> _writeChunk;
    private readonly SemaphoreSlim _gate = new(1, 1);
    /// <summary>Raised after the request that caused it has been handled, outside the transfer lock.</summary>
    public event Action<FileTransferProgress>? TransferChanged;

    /// <param name="freeSpaceProvider">Bytes available on the transfers volume; defaults to the real drive.</param>
    /// <param name="chunkWriter">Writes one chunk's plaintext at a byte offset (a seam for tests).</param>
    public FileReceiver(string tempDirectory, Func<string> downloadsDirectory, Func<DateTimeOffset>? clock = null,
        Func<long>? freeSpaceProvider = null, Func<FileStream, long, byte[], CancellationToken, Task>? chunkWriter = null)
    {
        _tempDirectory = tempDirectory; _downloadsDirectory = downloadsDirectory; _clock = clock ?? (() => DateTimeOffset.UtcNow);
        Directory.CreateDirectory(tempDirectory);
        // Sessions live in memory, so a partial file from an earlier run can never be finished.
        foreach (var leftover in Directory.EnumerateFiles(tempDirectory, "*.part").ToArray()) TryDelete(leftover);
        _freeSpace = freeSpaceProvider ?? (() => VolumeFreeSpace(tempDirectory));
        _writeChunk = chunkWriter ?? DefaultChunkWriter;
    }

    public static async Task DefaultChunkWriter(FileStream stream, long offset, byte[] bytes, CancellationToken token)
    {
        stream.Position = offset;
        await stream.WriteAsync(bytes, token);
    }

    /// <summary>Free bytes on the drive holding <paramref name="directory"/>; unknown free space does not block transfers.</summary>
    public static long VolumeFreeSpace(string directory)
    {
        try { return new DriveInfo(Path.GetPathRoot(Path.GetFullPath(directory))!).AvailableFreeSpace; }
        catch { return long.MaxValue; }
    }

    /// <summary>Remembered cancelled ids (test hook for pruning).</summary>
    public int CancelledTransferCount => _cancelled.Count;

    public Task<FileReceiveResult> OfferAsync(FileOfferPayload offer, byte[] pairKey, Guid sourceDeviceId, CancellationToken token = default) =>
        UnderGateAsync(events => Task.FromResult(Offer(offer, pairKey, sourceDeviceId, events)), token);

    private FileReceiveResult Offer(FileOfferPayload offer, byte[] pairKey, Guid sourceDeviceId, List<FileTransferProgress> events)
    {
        CleanupExpiredLocked(events);
        if (!TransferIdPattern.IsMatch(offer.TransferId)) return new(400, "invalidId");
        var id = Normalize(offer.TransferId);
        if (_sessions.ContainsKey(id)) return new(409, "duplicate");
        if (offer.ChunkSize <= 0 || offer.ChunkSize > FileTransferConstants.MaxChunkSize || offer.FileSize < 0 || offer.ChunkCount < 0 ||
            offer.ChunkCount != offer.FileSize / offer.ChunkSize + (offer.FileSize % offer.ChunkSize == 0 ? 0 : 1)) return new(400, "invalidOffer");
        if (_sessions.Values.Count(s => s.SourceDeviceId == sourceDeviceId) >= FileTransferConstants.MaxSessionsPerDevice)
            return new(429, "tooManyTransfers");
        // The committed term (bytes owed but not yet allocated on disk) is zero here: every
        // active session was preallocated by SetLength, so free space already excludes it.
        if (offer.FileSize > _freeSpace() - FileTransferConstants.FreeSpaceReserve) return new(400, "tooLarge");
        var path = Path.Combine(_tempDirectory, id + ".part");
        var stream = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.Read, 128 * 1024, FileOptions.Asynchronous | FileOptions.RandomAccess);
        try { stream.SetLength(offer.FileSize); }
        catch { stream.Dispose(); TryDelete(path); return new(400, "error"); }
        _cancelled.Remove(id);
        offer = offer with { TransferId = id, FileName = SafeName.File(offer.FileName) };
        var session = new Session(offer, sourceDeviceId, FileTransferCrypto.DeriveFileKey(pairKey, id), path, stream, _clock());
        _sessions[id] = session;
        events.Add(session.Report(FileTransferStatus.Active));
        return new(200, "ready");
    }

    /// <summary>
    /// Chunks are unauthenticated at the HTTP layer (anyone who sees <c>X-Transfer-Id</c> can post one),
    /// so a rejected chunk never touches the session: it stays intact for the real sender.
    /// </summary>
    public Task<FileReceiveResult> ChunkAsync(string transferId, int index, byte[] body, CancellationToken token = default) =>
        UnderGateAsync(events => ChunkLockedAsync(transferId, index, body, events, token), token);

    private async Task<FileReceiveResult> ChunkLockedAsync(string transferId, int index, byte[] body, List<FileTransferProgress> events, CancellationToken token)
    {
        CleanupExpiredLocked(events); var id = Normalize(transferId);
        if (!_sessions.TryGetValue(id, out var session)) return UnknownTransfer(id);
        if (index < 0 || index >= session.Offer.ChunkCount) return new(400, "badIndex");
        byte[] plaintext;
        try { plaintext = FileTransferCrypto.OpenChunk(session.Key, index, body); }
        catch { return new(400, "decryptFailed"); }
        var expected = index == session.Offer.ChunkCount - 1
            ? checked((int)(session.Offer.FileSize - (long)index * session.Offer.ChunkSize)) : session.Offer.ChunkSize;
        if (plaintext.Length != expected) return new(400, "badSize");
        // The index counts as received only once its bytes are on disk; a retry rewrites it.
        if (!session.Received.Contains(index))
        {
            try { await _writeChunk(session.Stream, (long)index * session.Offer.ChunkSize, plaintext, token); }
            catch (Exception) when (!token.IsCancellationRequested) { return new(400, "writeFailed"); }
            session.Received.Add(index);
            session.BytesReceived += expected;
        }
        session.LastActivity = _clock();
        events.Add(session.Report(FileTransferStatus.Active));
        return new(200, "ok", session.Received.Count);
    }

    public Task<FileReceiveResult> FinishAsync(string transferId, Guid sourceDeviceId, CancellationToken token = default) =>
        UnderGateAsync(events => FinishLockedAsync(transferId, sourceDeviceId, events, token), token);

    private async Task<FileReceiveResult> FinishLockedAsync(string transferId, Guid sourceDeviceId, List<FileTransferProgress> events, CancellationToken token)
    {
        CleanupExpiredLocked(events); var id = Normalize(transferId);
        if (!_sessions.TryGetValue(id, out var session)) return UnknownTransfer(id);
        // Another paired device must not learn of, or finish, this device's transfer.
        if (session.SourceDeviceId != sourceDeviceId) return new(404, "unknown");
        if (session.Received.Count != session.Offer.ChunkCount) return new(409, "incomplete");
        string destination;
        try
        {
            session.Stream.Dispose();
            string hash;
            await using (var file = new FileStream(session.Path, FileMode.Open, FileAccess.Read, FileShare.Read, 128 * 1024, FileOptions.Asynchronous | FileOptions.SequentialScan))
                hash = await ContentHasher.FileHashAsync(file, token);
            if (!string.Equals(hash, session.Offer.FileHash, StringComparison.OrdinalIgnoreCase)) return FailLocked(id, session, 422, "hashMismatch", events);
            var downloads = _downloadsDirectory();
            Directory.CreateDirectory(downloads);
            destination = CollisionSafePath(downloads, session.Offer.FileName);
            File.Move(session.Path, destination);
            MarkAsDownloaded(destination);
        }
        catch (Exception) when (!token.IsCancellationRequested) { return FailLocked(id, session, 422, "error", events); }
        catch { FailLocked(id, session, 422, "error", events); throw; }
        _sessions.Remove(id);
        events.Add(session.Report(FileTransferStatus.Completed, destination));
        return new(200, "complete", SavedPath: destination);
    }

    public Task<FileReceiveResult> CancelAsync(string transferId, Guid sourceDeviceId, CancellationToken token = default) =>
        UnderGateAsync(events => Task.FromResult(Cancel(transferId, sourceDeviceId, events)), token);

    private FileReceiveResult Cancel(string transferId, Guid sourceDeviceId, List<FileTransferProgress> events)
    {
        CleanupExpiredLocked(events); var id = Normalize(transferId);
        if (_sessions.TryGetValue(id, out var owned) && owned.SourceDeviceId != sourceDeviceId) return new(404, "unknown");
        _cancelled[id] = _clock();
        if (_sessions.Remove(id, out var session)) { session.Stream.Dispose(); TryDelete(session.Path); events.Add(session.Report(FileTransferStatus.Cancelled)); }
        return new(200, "cancelled");
    }

    /// <summary>
    /// Stops receiving from this side: every transfer, only those from <paramref name="fromDeviceId"/>, or
    /// only <paramref name="transferId"/>. The sender's next request is answered 410.
    /// </summary>
    public Task StopReceivingAsync(Guid? fromDeviceId = null, string? transferId = null, CancellationToken token = default) =>
        UnderGateAsync(events =>
        {
            foreach (var (id, session) in _sessions
                         .Where(pair => fromDeviceId is null || pair.Value.SourceDeviceId == fromDeviceId)
                         .Where(pair => transferId is null || pair.Key == Normalize(transferId)).ToArray())
                Cancel(id, session.SourceDeviceId, events);
            return Task.FromResult(new FileReceiveResult(200, "cancelled"));
        }, token);

    /// <summary>Drops transfers whose sender went quiet; also done on every request.</summary>
    public Task CleanupExpiredAsync(CancellationToken token = default) =>
        UnderGateAsync(events =>
        {
            CleanupExpiredLocked(events);
            return Task.FromResult(new FileReceiveResult(200, "ok"));
        }, token);

    private void CleanupExpiredLocked(List<FileTransferProgress> events)
    {
        foreach (var (id, session) in _sessions.Where(p => _clock() - p.Value.LastActivity >= FileTransferConstants.SessionIdleTimeout).ToArray())
            FailLocked(id, session, 404, "idleTimeout", events);
        foreach (var pair in _cancelled.Where(p => _clock() - p.Value >= FileTransferConstants.CancelledRetention).ToArray()) _cancelled.Remove(pair.Key);
    }
    private FileReceiveResult UnknownTransfer(string id) => _cancelled.ContainsKey(id) ? new(410, "cancelled") : new(404, "unknown");
    private FileReceiveResult FailLocked(string id, Session session, int code, string status, List<FileTransferProgress> events) { session.Stream.Dispose(); TryDelete(session.Path); _sessions.Remove(id); events.Add(session.Report(FileTransferStatus.Failed, error: status)); return new(code, status); }

    /// <summary>
    /// Runs <paramref name="body"/> under the transfer lock and raises the <see cref="TransferChanged"/>
    /// events it collected only once the lock is released, so a handler (UI work, a dialog) can neither
    /// hold up other transfers nor deadlock by calling back into the receiver.
    /// </summary>
    private async Task<FileReceiveResult> UnderGateAsync(Func<List<FileTransferProgress>, Task<FileReceiveResult>> body, CancellationToken token)
    {
        var events = new List<FileTransferProgress>();
        try
        {
            await _gate.WaitAsync(token);
            try { return await body(events); }
            finally { _gate.Release(); }
        }
        finally
        {
            foreach (var change in events) TransferChanged?.Invoke(change);
        }
    }
    private static string Normalize(string id) => id.ToLowerInvariant();
    private static void TryDelete(string path) { try { File.Delete(path); } catch { } }
    /// <summary>
    /// Tags a received file as coming from another computer (Mark of the Web, <c>ZoneId=3</c>) so
    /// SmartScreen and Office treat it as untrusted. NTFS-only and best effort: a failure (FAT32,
    /// network share) never fails the transfer.
    /// </summary>
    private static void MarkAsDownloaded(string path)
    {
        if (!OperatingSystem.IsWindows()) return;
        try { File.WriteAllText(path + ":Zone.Identifier", "[ZoneTransfer]\r\nZoneId=3\r\n"); }
        catch { }
    }

    private static string CollisionSafePath(string directory, string name) { var path = Path.Combine(directory, name); for (var n = 2; Path.Exists(path); n++) path = Path.Combine(directory, $"{Path.GetFileNameWithoutExtension(name)} ({n}){Path.GetExtension(name)}"); return path; }
    public void Dispose() { foreach (var session in _sessions.Values) { session.Stream.Dispose(); TryDelete(session.Path); } _gate.Dispose(); }
}
