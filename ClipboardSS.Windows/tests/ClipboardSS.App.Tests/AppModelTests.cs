using System.Windows;
using System.Windows.Threading;
using ClipboardSS.Core.Models;

namespace ClipboardSS.App.Tests;

/// <summary>The app without its windows, on the clipboard of Windows. Mirrors AppModelBroadcastTests.swift.</summary>
public sealed class AppModelTests
{
    [Fact]
    public Task OnlyWhatIsCopiedInOtherAppsIsSent() => UiThread.RunAsync(async () =>
    {
        using var app = new SampleApp();
        var phone = await app.PairAsync("Pixel 9", SampleApp.PhoneHost);
        await app.PairAsync("Desk PC", "192.168.1.20");

        // The clipboard holds pictures as PNG, whatever they were received as.
        await ChangeAsync(app, () => app.Model.Receive(Photo(), phone, DateTimeOffset.UtcNow));
        Assert.Single(app.Model.Clips);
        Assert.Empty(app.SentTo);

        await ChangeAsync(app, () => Clipboard.SetText("copied elsewhere"));
        Assert.Equal("copied elsewhere", app.Model.Clips[0].Text);
        Assert.Equal(["192.168.1.20", SampleApp.PhoneHost], app.SentTo.Order());

        // A copy from the history stays on this PC.
        app.SentTo.Clear();
        await ChangeAsync(app, () => app.Model.Copy(app.Model.Clips[1]));
        Assert.Empty(app.SentTo);

        // Nor is anything sent that was copied during a pause.
        app.Model.IsSyncPaused = true;
        await ChangeAsync(app, () => Clipboard.SetText("private"));
        app.Model.IsSyncPaused = false;
        Assert.DoesNotContain(app.Model.Clips, clip => clip.Text == "private");
        await ChangeAsync(app, () => Clipboard.SetText("public"));
        Assert.Equal("public", app.Model.Clips[0].Text);
        Assert.Equal(2, app.SentTo.Count);
    });

    [Fact]
    public Task AnOldPictureThatCannotBeDeletedDoesNotStopTheRest() => UiThread.RunAsync(async () =>
    {
        var isLocked = true;
        using var app = new SampleApp(path =>
        {
            if (isLocked) throw new IOException("The file is in use.");
            File.Delete(path);
        });
        await app.PairAsync("Pixel 9", SampleApp.PhoneHost);
        app.StoreTime = DateTimeOffset.UtcNow.AddYears(-1);
        app.Model.Store.AddImageData(SamplePicture.Png(), "png");
        app.StoreTime = null;

        app.Model.Refresh();
        await ChangeAsync(app, () => Clipboard.SetText("copied elsewhere"));
        Assert.Single(app.SentTo);
        Assert.Equal(2, app.Model.Clips.Count);

        app.Model.Delete(app.Model.Clips[1]);
        Assert.Equal("The file is in use.", app.Model.LastError);

        isLocked = false;
        app.Model.Refresh();
        Assert.Single(app.Model.Clips);
    });

    [Fact]
    public Task TheFilesOfOneShareAskOnceWhereTheyGo() => UiThread.RunAsync(async () =>
    {
        using var app = new SampleApp();
        var phone = await app.PairAsync("Pixel 9", SampleApp.PhoneHost);
        var folder = Directory.CreateTempSubdirectory("ClipboardSSTests-").FullName;
        var questions = new List<string>();
        var dispatcher = Dispatcher.CurrentDispatcher;
        app.Model.AskForReceivePreference = () =>
        {
            questions.Add("preference");
            if (questions.Count > 1) return MessageBoxResult.Cancel;
            // The next file arrives while the question is on the screen.
            var dialog = new DispatcherFrame();
            _ = app.ReceiveAsync("two.txt", 20, phone).ContinueWith(
                _ => dispatcher.BeginInvoke(() => dialog.Continue = false, DispatcherPriority.ApplicationIdle), TaskScheduler.Default);
            Dispatcher.PushFrame(dialog);
            return MessageBoxResult.Cancel;
        };
        app.Model.ChooseFolder = () =>
        {
            questions.Add("folder");
            return folder;
        };

        await app.ReceiveAsync("one.txt", 10, phone);
        await app.ReceiveAsync("three.txt", 30, phone);
        await UntilAsync(() => app.Announced.Count == 3);

        Assert.Equal(["preference", "folder"], questions);
        Assert.Equal(
            new[] { "one.txt", "three.txt", "two.txt" }.Select(name => Path.Combine(folder, name)),
            app.Announced.Order());
        Assert.All(app.Announced, path => Assert.True(File.Exists(path)));
        // "Show in folder" finds them there.
        Assert.Equal(app.Announced.Order(), app.Model.Devices.Snapshot().Activity.Select(entry => entry.SavedPath!).Order());
        Directory.Delete(folder, true);
    });

    [Fact]
    public Task AChosenFolderIsAlsoForTheFileThatAsked() => UiThread.RunAsync(async () =>
    {
        using var app = new SampleApp();
        var phone = await app.PairAsync("Pixel 9", SampleApp.PhoneHost);
        var folder = Directory.CreateTempSubdirectory("ClipboardSSTests-").FullName;
        app.Model.AskForReceivePreference = () => MessageBoxResult.No;
        app.Model.ChooseFolder = () => folder;

        await app.ReceiveAsync("one.txt", 10, phone);
        await UntilAsync(() => app.Announced.Count == 1);

        Assert.Equal([Path.Combine(folder, "one.txt")], app.Announced);
        Assert.Equal($"Files you receive are saved to {folder}.", app.Model.ReceiveDestinationNote);
        Directory.Delete(folder, true);
    });

    private static async Task UntilAsync(Func<bool> condition)
    {
        for (var attempt = 0; attempt < 100 && !condition(); attempt++) await Task.Delay(50, TestContext.Current.CancellationToken);
    }

    private static ClipPayload Photo() => new()
    {
        Id = Guid.NewGuid(),
        Type = ClipType.Image,
        CreatedAt = DateTimeOffset.UtcNow,
        ImageBase64 = Convert.ToBase64String(SamplePicture.Jpeg()),
        ImageExtension = "jpg",
        PreviewText = "",
        ContentHash = "photo",
        SourceDeviceName = "Pixel 9",
    };

    /// <summary>Changes the clipboard and waits until the app has dealt with it.</summary>
    private static async Task ChangeAsync(SampleApp app, Action change)
    {
        var changed = new TaskCompletionSource();
        void Report(object? sender, EventArgs args) => changed.TrySetResult();
        app.Clipboard.Changed += Report;
        change();
        await changed.Task.WaitAsync(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken);
        app.Clipboard.Changed -= Report;
        // The app waits a little, for apps that report a copy in several steps.
        await Task.Delay(1000, TestContext.Current.CancellationToken);
    }
}
