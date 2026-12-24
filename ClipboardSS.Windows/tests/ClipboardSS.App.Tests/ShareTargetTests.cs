using System.Xml.Linq;
using ClipboardSS.App;
using ClipboardSS.App.UI;
using ClipboardSS.Core.Models;
using ClipboardSS.Core.Sync;

namespace ClipboardSS.App.Tests;

public sealed class ShareTargetTests
{
    [Fact]
    public void PackageManifestRegistersStorageItemsForAnyFileType()
    {
        var root = FindRepositoryRoot();
        var manifest = XDocument.Load(Path.Combine(root, "ClipboardSS.Windows", "Packaging", "AppxManifest.xml"));
        XNamespace uap = "http://schemas.microsoft.com/appx/manifest/uap/windows10";

        var shareTarget = manifest.Descendants(uap + "ShareTarget").Single();
        Assert.NotNull(shareTarget.Descendants(uap + "SupportsAnyFileType").SingleOrDefault());
        Assert.Contains(shareTarget.Elements(uap + "DataFormat"), item => item.Value == "StorageItems");
    }

    [Fact]
    public void StagedFileCleanupDeletesFilesAndIgnoresMissingPaths()
    {
        var directory = Path.Combine(Path.GetTempPath(), $"ClipboardSS-share-test-{Guid.NewGuid():N}");
        Directory.CreateDirectory(directory);
        var first = Path.Combine(directory, "first.pdf");
        var second = Path.Combine(directory, "second.pdf");
        File.WriteAllText(first, "first");
        File.WriteAllText(second, "second");

        try
        {
            ShareFileStaging.DeleteFiles([first, second, Path.Combine(directory, "missing.pdf")]);
            Assert.False(File.Exists(first));
            Assert.False(File.Exists(second));
        }
        finally
        {
            Directory.Delete(directory, true);
        }
    }

    [Fact]
    public void AnOfflineDeviceCanBeChosenButNotAPausedOne()
    {
        static DeviceSnapshot Device(string name, bool connected, DeviceStatus status) =>
            new(new PairedDevice(Guid.NewGuid(), name, null, connected), status, false, false, null, new DeviceTimes(), []);
        var snapshot = new DevicesSnapshot(
            DateTimeOffset.UtcNow,
            false,
            [Device("Phone", true, DeviceStatus.Offline), Device("Tablet", false, DeviceStatus.Paused)],
            []);

        Assert.Equal("Phone", Assert.Single(ShareTargetWindow.Targets(snapshot)).Device.Name);
    }

    private static string FindRepositoryRoot()
    {
        var directory = new DirectoryInfo(AppContext.BaseDirectory);
        while (directory is not null)
        {
            if (File.Exists(Path.Combine(directory.FullName, "ClipboardSS.Windows", "ClipboardSS.Windows.sln")))
                return directory.FullName;
            directory = directory.Parent;
        }
        throw new DirectoryNotFoundException("Could not locate the ClipboardSS repository root.");
    }
}
