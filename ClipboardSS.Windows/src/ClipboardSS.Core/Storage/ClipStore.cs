using System.Runtime.ExceptionServices;
using System.Text.Json;
using ClipboardSS.Core.Crypto;
using ClipboardSS.Core.Json;
using ClipboardSS.Core.Models;

namespace ClipboardSS.Core.Storage;

public sealed class ClipStore
{
    public static readonly TimeSpan DefaultExpiration = TimeSpan.FromDays(7);
    public const int DefaultMaxUnpinnedClips = 500;
    public const long DefaultMaxImageBytes = 500L * 1024 * 1024;

    /// <summary>How much of a text its preview keeps. A list shows a few lines of it at most.</summary>
    public const int MaxPreviewLength = 500;

    private readonly object _gate = new();
    private readonly Func<DateTimeOffset> _now;
    private readonly TimeSpan _expiration;
    private readonly int _maxUnpinnedClips;
    private readonly long _maxImageBytes;
    private readonly Action<string> _deleteFile;
    private readonly string _metadataPath;
    private readonly string _imageDirectory;
    private List<ClipItem> _items;

    public ClipStore(
        string storageDirectory,
        Func<DateTimeOffset>? now = null,
        TimeSpan? expiration = null,
        int maxUnpinnedClips = DefaultMaxUnpinnedClips,
        long maxImageBytes = DefaultMaxImageBytes,
        Action<string>? deleteFile = null)
    {
        StorageDirectory = Path.GetFullPath(storageDirectory);
        _now = now ?? (() => DateTimeOffset.UtcNow);
        _expiration = expiration ?? DefaultExpiration;
        _maxUnpinnedClips = maxUnpinnedClips;
        _maxImageBytes = maxImageBytes;
        _deleteFile = deleteFile ?? File.Delete;
        _metadataPath = Path.Combine(StorageDirectory, "clips.json");
        _imageDirectory = Path.Combine(StorageDirectory, "Images");
        Directory.CreateDirectory(StorageDirectory);
        Directory.CreateDirectory(_imageDirectory);
        _items = [];
        if (File.Exists(_metadataPath))
        {
            try
            {
                _items = JsonSerializer.Deserialize<List<ClipItem>>(File.ReadAllBytes(_metadataPath), WireJson.Options)
                    ?? [];
            }
            catch (JsonException)
            {
                QuarantinedFilePath = CorruptStateFile.Quarantine(_metadataPath, _now());
            }
        }
    }

    public string StorageDirectory { get; }

    /// <summary>Where an unreadable clips.json was moved at launch, so the UI can tell the user once.</summary>
    public string? QuarantinedFilePath { get; }

    public IReadOnlyList<ClipItem> Items
    {
        get
        {
            lock (_gate)
            {
                return _items.ToArray();
            }
        }
    }

    public ClipItem AddText(string text)
    {
        var clip = new ClipItem
        {
            Type = ClipType.Text,
            CreatedAt = _now(),
            Text = text,
            PreviewText = Preview(text, whenBlank: "Empty text"),
            ContentHash = ContentHasher.TextHash(text),
        };

        lock (_gate)
        {
            return Upsert(clip);
        }
    }

    public ClipItem AddImageData(
        ReadOnlySpan<byte> data,
        string fileExtension,
        string previewText = "Image")
    {
        var hash = ContentHasher.ImageHash(data);
        lock (_gate)
        {
            var existing = _items.FirstOrDefault(item => item.ContentHash == hash);
            if (existing is not null)
            {
                return RefreshExisting(existing);
            }

            var extension = SanitizedImageExtension(fileExtension);
            var fileName = $"{Guid.NewGuid():D}.{extension}";
            var relativePath = Path.Combine("Images", fileName);
            var path = Path.Combine(StorageDirectory, relativePath);
            AtomicFile.WriteAllBytes(path, data);
            var clip = new ClipItem
            {
                Type = ClipType.Image,
                CreatedAt = _now(),
                ImagePath = relativePath,
                PreviewText = Preview(previewText, whenBlank: "Image"),
                ContentHash = hash,
            };
            try
            {
                return Upsert(clip);
            }
            catch
            {
                // Nothing lists the file, so nothing would ever delete it.
                TryDelete(path);
                throw;
            }
        }
    }

    /// <summary>The beginning of a text, on one line.</summary>
    private static string Preview(string text, string whenBlank)
    {
        var start = text.AsSpan().TrimStart();
        if (start.Length > MaxPreviewLength)
        {
            start = start[..(char.IsHighSurrogate(start[MaxPreviewLength - 1]) ? MaxPreviewLength - 1 : MaxPreviewLength)];
        }

        return start.IsEmpty ? whenBlank : start.TrimEnd().ToString().Replace('\n', ' ');
    }

    /// <summary>
    /// Returns the lowercased extension when it is 1-5 ASCII letters or digits, otherwise "png".
    /// The extension is peer-supplied, so anything else (separators, dots, "..") is discarded.
    /// </summary>
    public static string SanitizedImageExtension(string fileExtension)
    {
        if (fileExtension.Length is < 1 or > 5)
        {
            return "png";
        }

        foreach (var character in fileExtension)
        {
            if (!char.IsAsciiLetterOrDigit(character))
            {
                return "png";
            }
        }

        return fileExtension.ToLowerInvariant();
    }

    public void SetPinned(Guid id, bool isPinned)
    {
        lock (_gate)
        {
            var clip = _items.FirstOrDefault(item => item.Id == id);
            if (clip is null)
            {
                return;
            }

            clip.IsPinned = isPinned;
            Save();
        }
    }

    public void MarkCopied(Guid id)
    {
        lock (_gate)
        {
            var index = _items.FindIndex(item => item.Id == id);
            if (index < 0)
            {
                return;
            }

            var clip = _items[index];
            clip.LastCopiedAt = _now();
            _items.RemoveAt(index);
            _items.Insert(0, clip);
            Save();
        }
    }

    public void Delete(Guid id)
    {
        lock (_gate)
        {
            var index = _items.FindIndex(item => item.Id == id);
            if (index < 0)
            {
                return;
            }

            // The file first: if it cannot be deleted, memory and clips.json still agree.
            DeleteImageFileIfNeeded(_items[index]);
            _items.RemoveAt(index);
            Save();
        }
    }

    public void CleanupExpiredClips()
    {
        lock (_gate)
        {
            var cutoff = _now() - _expiration;
            var expired = _items.Where(item => !item.IsPinned && item.CreatedAt < cutoff).ToArray();
            if (expired.Length == 0)
            {
                return;
            }

            // Only the clips whose files are gone, so that one that failed is tried again next time.
            var removed = new HashSet<Guid>();
            Exception? failure = null;
            foreach (var clip in expired)
            {
                try
                {
                    DeleteImageFileIfNeeded(clip);
                    removed.Add(clip.Id);
                }
                catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
                {
                    failure ??= exception;
                }
            }

            if (removed.Count > 0)
            {
                _items.RemoveAll(item => removed.Contains(item.Id));
                Save();
            }

            if (failure is not null)
            {
                ExceptionDispatchInfo.Throw(failure);
            }
        }
    }

    public IReadOnlyList<ClipItem> Clips(string query, ClipFilter filter = ClipFilter.All)
    {
        var normalizedQuery = query.Trim().ToLowerInvariant();
        lock (_gate)
        {
            return _items.Where(clip =>
            {
                var matchesFilter = filter switch
                {
                    ClipFilter.All => true,
                    ClipFilter.Text => clip.Type == ClipType.Text,
                    ClipFilter.Image => clip.Type == ClipType.Image,
                    ClipFilter.Pinned => clip.IsPinned,
                    _ => false,
                };
                var matchesQuery = normalizedQuery.Length == 0
                    || clip.PreviewText.Contains(normalizedQuery, StringComparison.OrdinalIgnoreCase)
                    || (clip.Text?.Contains(normalizedQuery, StringComparison.OrdinalIgnoreCase) ?? false);
                return matchesFilter && matchesQuery;
            }).ToArray();
        }
    }

    private ClipItem Upsert(ClipItem clip)
    {
        var existing = _items.FirstOrDefault(item => item.ContentHash == clip.ContentHash);
        if (existing is not null)
        {
            return RefreshExisting(existing);
        }

        var previousItems = _items.ToList();
        _items.Insert(0, clip);
        var evicted = EvictForHistoryCaps();
        try
        {
            Save();
        }
        catch
        {
            // Nothing is lost: memory goes back to what clips.json still lists.
            _items = previousItems;
            throw;
        }

        // Only once clips.json no longer lists them; a failure leaves an orphan file, not a broken clip.
        foreach (var path in evicted.Where(item => item.ImagePath is not null).Select(FullImagePath))
        {
            TryDelete(path);
        }

        return clip;
    }

    /// <summary>
    /// Takes the oldest unpinned clips out of memory until at most <see cref="_maxUnpinnedClips"/> of
    /// them are left and images take up at most <see cref="_maxImageBytes"/>, and returns them so that
    /// their files can be deleted after the save. Never a pinned clip, and never the newest.
    /// </summary>
    private List<ClipItem> EvictForHistoryCaps()
    {
        var unpinnedCount = _items.Count(item => !item.IsPinned);
        var imageBytes = _items.Sum(ImageFileSize);
        var evicted = new List<ClipItem>();
        for (var index = _items.Count - 1; index > 0; index--)
        {
            var isOverCount = unpinnedCount > _maxUnpinnedClips;
            if (!isOverCount && imageBytes <= _maxImageBytes)
            {
                break;
            }

            var clip = _items[index];
            if (clip.IsPinned || (!isOverCount && clip.ImagePath is null))
            {
                continue;
            }

            imageBytes -= ImageFileSize(clip);
            unpinnedCount--;
            evicted.Add(clip);
            _items.RemoveAt(index);
        }

        return evicted;
    }

    private long ImageFileSize(ClipItem clip)
    {
        if (clip.ImagePath is null)
        {
            return 0;
        }

        var file = new FileInfo(FullImagePath(clip));
        return file.Exists ? file.Length : 0;
    }

    private string FullImagePath(ClipItem clip) => Path.Combine(StorageDirectory, clip.ImagePath!);

    private ClipItem RefreshExisting(ClipItem existing)
    {
        var index = _items.FindIndex(item => item.Id == existing.Id);
        if (index < 0)
        {
            return existing;
        }

        _items.RemoveAt(index);
        existing.CreatedAt = _now();
        _items.Insert(0, existing);
        Save();
        return existing;
    }

    private void Save() =>
        AtomicFile.WriteAllBytes(
            _metadataPath,
            JsonSerializer.SerializeToUtf8Bytes(_items, WireJson.IndentedOptions));

    private void DeleteImageFileIfNeeded(ClipItem clip)
    {
        if (clip.ImagePath is not null && File.Exists(FullImagePath(clip)))
        {
            _deleteFile(FullImagePath(clip));
        }
    }

    private void TryDelete(string path)
    {
        try
        {
            _deleteFile(path);
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
        {
            // It only takes up space.
        }
    }
}
