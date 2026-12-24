using System.IO.Compression;
using ClipboardSS.Core.Sync;

namespace ClipboardSS.Core.Tests;

public sealed class FolderArchiverTests
{
    private static CancellationToken Token => TestContext.Current.CancellationToken;

    [Fact]
    public void ZipsFolderWithItselfAtTheRootAndKeepsNamesUnique()
    {
        using var directory = new TemporaryDirectory();
        var folder = Path.Combine(directory.Path, "Schema Therapy 2");
        Directory.CreateDirectory(Path.Combine(folder, "sub"));
        File.WriteAllText(Path.Combine(folder, "sub", "inner.txt"), "inner");
        var output = Path.Combine(directory.Path, "out");

        var first = FolderArchiver.Zip(folder, output, Token);
        var second = FolderArchiver.Zip(folder + Path.DirectorySeparatorChar, output, Token);

        Assert.Equal("Schema Therapy 2.zip", Path.GetFileName(first));
        Assert.Equal("Schema Therapy 2-2.zip", Path.GetFileName(second));
        using var archive = ZipFile.OpenRead(first);
        var entry = Assert.Single(archive.Entries, item => item.Name == "inner.txt");
        Assert.Equal("Schema Therapy 2/sub/inner.txt", entry.FullName.Replace('\\', '/'));
        Assert.True(Directory.Exists(folder));
    }

    [Fact]
    public async Task CancellingStopsTheZipping()
    {
        using var directory = new TemporaryDirectory();
        var folder = Path.Combine(directory.Path, "Big");
        Directory.CreateDirectory(folder);
        const int size = 64 * 1024 * 1024;
        var content = new byte[size];
        new Random(1).NextBytes(content);
        File.WriteAllBytes(Path.Combine(folder, "video.mp4"), content);
        using var cancellation = new CancellationTokenSource();

        var zipping = Task.Run(() => FolderArchiver.Zip(folder, directory.Path, cancellation.Token));
        var archive = new FileInfo(Path.Combine(directory.Path, "Big.zip"));
        while (!archive.Exists || archive.Length == 0)
        {
            Assert.False(zipping.IsCompleted);
            await Task.Delay(1, Token);
            archive.Refresh();
        }
        cancellation.Cancel();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => zipping);
        archive.Refresh();
        Assert.InRange(archive.Length, 0, size - 1);
    }

    [Fact]
    public void MissingFolderThrows()
    {
        using var directory = new TemporaryDirectory();
        Assert.Throws<DirectoryNotFoundException>(() =>
            FolderArchiver.Zip(Path.Combine(directory.Path, "nope"), directory.Path, Token));
    }
}
