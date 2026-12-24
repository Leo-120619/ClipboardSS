using System.IO.Compression;

namespace ClipboardSS.Core.Sync;

/// <summary>
/// Turns a folder into a single <c>.zip</c> so it can travel through the one-file transfer
/// protocol, matching the Mac app: the archive holds the folder itself at its root.
/// </summary>
public static class FolderArchiver
{
    /// <summary>Zips <paramref name="directory"/> into <paramref name="destinationDirectory"/> as
    /// <c>&lt;folder name&gt;.zip</c> (made unique if taken) and returns the archive path.</summary>
    public static string Zip(string directory, string destinationDirectory, CancellationToken cancellationToken)
    {
        var source = Path.GetFullPath(directory).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        if (!Directory.Exists(source)) throw new DirectoryNotFoundException($"Folder not found: {directory}");
        Directory.CreateDirectory(destinationDirectory);

        var name = Path.GetFileName(source);
        if (string.IsNullOrWhiteSpace(name)) name = "Folder";
        var destination = Path.Combine(destinationDirectory, $"{name}.zip");
        for (var counter = 2; File.Exists(destination); counter++)
            destination = Path.Combine(destinationDirectory, $"{name}-{counter}.zip");

        using var file = new FileStream(destination, FileMode.CreateNew);
        ZipFile.CreateFromDirectory(
            source, new StoppableStream(file, cancellationToken), CompressionLevel.Optimal, includeBaseDirectory: true);
        return destination;
    }

    /// <summary>Takes no more once cancelled, the only way to stop <see cref="ZipFile"/> in the middle of a folder.</summary>
    private sealed class StoppableStream(Stream inner, CancellationToken cancellationToken) : Stream
    {
        public override void Write(ReadOnlySpan<byte> buffer)
        {
            cancellationToken.ThrowIfCancellationRequested();
            inner.Write(buffer);
        }

        public override void Write(byte[] buffer, int offset, int count) => Write(buffer.AsSpan(offset, count));

        public override bool CanRead => inner.CanRead;
        public override bool CanSeek => inner.CanSeek;
        public override bool CanWrite => inner.CanWrite;
        public override long Length => inner.Length;
        public override long Position { get => inner.Position; set => inner.Position = value; }
        public override void Flush() => inner.Flush();
        public override int Read(byte[] buffer, int offset, int count) => inner.Read(buffer, offset, count);
        public override long Seek(long offset, SeekOrigin origin) => inner.Seek(offset, origin);
        public override void SetLength(long value) => inner.SetLength(value);
    }
}
