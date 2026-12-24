using ClipboardSS.Core.Models;
using ClipboardSS.Core.Storage;

namespace ClipboardSS.Core.Tests;

public sealed class ClipStoreTests
{
    [Fact]
    public void StoresNewestFirstAndReloadsFromDisk()
    {
        using var directory = new TemporaryDirectory();
        var clock = new TestClock(DateTimeOffset.FromUnixTimeSeconds(1_000));
        var store = new ClipStore(directory.Path, clock.Now);

        var first = store.AddText("first");
        clock.Advance(TimeSpan.FromSeconds(10));
        var second = store.AddText("second");

        Assert.Equal([second.Id, first.Id], store.Items.Select(item => item.Id));
        var reloaded = new ClipStore(directory.Path, clock.Now);
        Assert.Equal(["second", "first"], reloaded.Items.Select(item => item.Text));
    }

    [Fact]
    public void DeduplicatesByHashRefreshesTimestampAndPreservesIdentityAndPin()
    {
        using var directory = new TemporaryDirectory();
        var clock = new TestClock(DateTimeOffset.FromUnixTimeSeconds(2_000));
        var store = new ClipStore(directory.Path, clock.Now);
        var original = store.AddText("repeat");
        store.SetPinned(original.Id, true);
        clock.Advance(TimeSpan.FromSeconds(20));

        var duplicate = store.AddText("repeat");

        Assert.Equal(original.Id, duplicate.Id);
        Assert.Single(store.Items);
        Assert.True(store.Items[0].IsPinned);
        Assert.Equal(clock.Now(), store.Items[0].CreatedAt);
    }

    [Fact]
    public void MarkCopiedSetsTimestampAndMovesClipToFront()
    {
        using var directory = new TemporaryDirectory();
        var clock = new TestClock(DateTimeOffset.FromUnixTimeSeconds(3_000));
        var store = new ClipStore(directory.Path, clock.Now);
        var first = store.AddText("first");
        var second = store.AddText("second");
        clock.Advance(TimeSpan.FromMinutes(1));

        store.MarkCopied(first.Id);

        Assert.Equal([first.Id, second.Id], store.Items.Select(item => item.Id));
        Assert.Equal(clock.Now(), store.Items[0].LastCopiedAt);
    }

    [Fact]
    public void RemovesOnlyUnpinnedClipsOlderThanSevenDays()
    {
        using var directory = new TemporaryDirectory();
        var clock = new TestClock(DateTimeOffset.FromUnixTimeSeconds(4_000));
        var store = new ClipStore(directory.Path, clock.Now);
        var expired = store.AddText("expired");
        var pinned = store.AddText("pinned");
        store.SetPinned(pinned.Id, true);
        clock.Advance(TimeSpan.FromDays(8) + TimeSpan.FromSeconds(1));
        var fresh = store.AddText("fresh");

        store.CleanupExpiredClips();

        Assert.DoesNotContain(store.Items, item => item.Id == expired.Id);
        Assert.Contains(store.Items, item => item.Id == pinned.Id);
        Assert.Contains(store.Items, item => item.Id == fresh.Id);
    }

    [Fact]
    public void StoresImagesAsFilesDeduplicatesAndDeletesBackingFile()
    {
        using var directory = new TemporaryDirectory();
        var clock = new TestClock(DateTimeOffset.FromUnixTimeSeconds(5_000));
        var store = new ClipStore(directory.Path, clock.Now);
        byte[] imageData = [0x89, 0x50, 0x4e, 0x47];
        var clip = store.AddImageData(imageData, "png", "Screenshot");
        var imagePath = clip.ResolveImagePath(directory.Path);

        Assert.Equal(imageData, File.ReadAllBytes(imagePath));
        Assert.Equal(clip.Id, store.AddImageData(imageData, "jpg").Id);
        Assert.Single(Directory.GetFiles(System.IO.Path.Combine(directory.Path, "Images")));

        store.Delete(clip.Id);
        Assert.False(File.Exists(imagePath));
    }

    [Fact]
    public void PreviewSearchAndFiltersMatchSwiftBehavior()
    {
        using var directory = new TemporaryDirectory();
        var store = new ClipStore(directory.Path);
        var empty = store.AddText(" \n\t ");
        var searchable = store.AddText("First line\nSecret second line");
        var image = store.AddImageData([1, 2, 3], "png", "Receipt image");
        store.SetPinned(image.Id, true);

        Assert.Equal("Empty text", empty.PreviewText);
        Assert.Equal("First line Secret second line", searchable.PreviewText);
        Assert.Equal([searchable.Id], store.Clips("second", ClipFilter.Text).Select(item => item.Id));
        Assert.Equal([image.Id], store.Clips("receipt", ClipFilter.Image).Select(item => item.Id));
        Assert.Equal([image.Id], store.Clips(string.Empty, ClipFilter.Pinned).Select(item => item.Id));
    }

    [Fact]
    public void APreviewIsOnlyTheBeginningOfALongText()
    {
        using var directory = new TemporaryDirectory();
        var store = new ClipStore(directory.Path);
        var text = "\n  " + new string('a', ClipStore.MaxPreviewLength - 1) + "😀" + new string('b', 1_000_000);

        var clip = store.AddText(text);

        Assert.Equal(text, clip.Text);
        // Never half of a character that takes two places.
        Assert.Equal(new string('a', ClipStore.MaxPreviewLength - 1), clip.PreviewText);
        var image = store.AddImageData([1, 2, 3], "png", text);
        Assert.Equal(clip.PreviewText, image.PreviewText);
        Assert.Equal("Image", store.AddImageData([4, 5, 6], "png", " ").PreviewText);
    }

    [Fact]
    public void HistoryIsCappedByCountAndSize()
    {
        using var directory = new TemporaryDirectory();
        var store = new ClipStore(directory.Path, maxUnpinnedClips: 3, maxImageBytes: 10);
        var pinned = store.AddText("pinned");
        store.SetPinned(pinned.Id, true);
        var texts = Enumerable.Range(0, 5).Select(index => store.AddText($"text {index}")).ToArray();

        // The three newest unpinned clips stay; a pinned one is never removed.
        Assert.Equal([texts[4].Id, texts[3].Id, texts[2].Id, pinned.Id], store.Items.Select(item => item.Id));

        // Three images of 4 bytes are more than 10, so the oldest unpinned one goes, with its file.
        var pinnedImage = store.AddImageData([1, 1, 1, 1], "png");
        store.SetPinned(pinnedImage.Id, true);
        var oldImage = store.AddImageData([2, 2, 2, 2], "png");
        var newImage = store.AddImageData([3, 3, 3, 3], "png");

        Assert.Contains(store.Items, item => item.Id == pinnedImage.Id);
        Assert.Contains(store.Items, item => item.Id == newImage.Id);
        Assert.DoesNotContain(store.Items, item => item.Id == oldImage.Id);
        Assert.False(File.Exists(oldImage.ResolveImagePath(directory.Path)));
        Assert.True(store.Items.Count(item => !item.IsPinned) <= 3);
        Assert.Equal(
            store.Items.Select(item => item.Id),
            new ClipStore(directory.Path).Items.Select(item => item.Id));
    }

    [Fact]
    public void AClipThatCannotBeSavedChangesNothing()
    {
        using var directory = new TemporaryDirectory();
        var store = new ClipStore(directory.Path, maxUnpinnedClips: 1);
        var old = store.AddImageData([4, 4, 4, 4], "png");
        var metadata = System.IO.Path.Combine(directory.Path, "clips.json");
        File.Delete(metadata);
        Directory.CreateDirectory(metadata);

        Assert.ThrowsAny<Exception>(() => store.AddText("new"));
        Assert.ThrowsAny<Exception>(() => store.AddImageData([5, 5, 5, 5], "png"));

        Assert.Equal([old.Id], store.Items.Select(item => item.Id));
        Assert.Equal(
            [old.ResolveImagePath(directory.Path)],
            Directory.GetFiles(System.IO.Path.Combine(directory.Path, "Images")));
    }

    [Fact]
    public void AClipWhoseFileCannotBeDeletedStaysListed()
    {
        using var directory = new TemporaryDirectory();
        var clock = new TestClock(DateTimeOffset.FromUnixTimeSeconds(6_000));
        var isInUse = true;
        var store = new ClipStore(directory.Path, clock.Now, deleteFile: path =>
        {
            if (isInUse) throw new IOException("In use");
            File.Delete(path);
        });
        var image = store.AddImageData([9, 9, 9, 9], "png");

        Assert.Throws<IOException>(() => store.Delete(image.Id));
        Assert.Equal([image.Id], store.Items.Select(item => item.Id));

        clock.Advance(TimeSpan.FromDays(8));
        store.AddText("fresh");
        Assert.Throws<IOException>(store.CleanupExpiredClips);
        Assert.Contains(store.Items, item => item.Id == image.Id);
        Assert.Contains(new ClipStore(directory.Path, clock.Now).Items, item => item.Id == image.Id);

        isInUse = false;
        store.CleanupExpiredClips();
        Assert.Equal(["fresh"], store.Items.Select(item => item.Text));
    }

    [Theory]
    [InlineData("png", "png")]
    [InlineData("JPG", "jpg")]
    [InlineData("", "png")]
    [InlineData("x/../../evil.cmd", "png")]
    [InlineData("a.b", "png")]
    [InlineData("toolongext", "png")]
    public void SanitizedImageExtension_AllowsOnlyShortAlphanumericExtensions(string input, string expected)
    {
        Assert.Equal(expected, ClipStore.SanitizedImageExtension(input));
    }

    [Fact]
    public void AddImageData_WithTraversalExtension_WritesInsideImagesDirectory()
    {
        using var directory = new TemporaryDirectory();
        var storage = System.IO.Path.Combine(directory.Path, "store");
        var store = new ClipStore(storage);
        var imagesDirectory = System.IO.Path.Combine(storage, "Images");
        var before = Directory.GetFiles(directory.Path, "*", SearchOption.AllDirectories).ToHashSet();

        store.AddImageData([0x89, 0x50, 0x4e, 0x47], "x/../../evil.cmd");

        var newFiles = Directory.GetFiles(directory.Path, "*", SearchOption.AllDirectories)
            .Where(path => !before.Contains(path))
            .Where(path => System.IO.Path.GetFileName(path) != "clips.json")
            .ToArray();
        var imageFile = Assert.Single(newFiles);
        Assert.Equal(imagesDirectory, System.IO.Path.GetDirectoryName(imageFile));
        Assert.Equal(".png", System.IO.Path.GetExtension(imageFile));
    }

    private sealed class TestClock(DateTimeOffset current)
    {
        private DateTimeOffset _current = current;
        public DateTimeOffset Now() => _current;
        public void Advance(TimeSpan interval) => _current += interval;
    }
}
