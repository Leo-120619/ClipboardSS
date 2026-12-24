namespace ClipboardSS.Core.Sync;

/// <summary>
/// The folder chosen for one run of received files. The files of a share arrive one after another, and the user
/// is asked once for all of them. The run ends when no file has arrived for a minute.
/// </summary>
public sealed class ReceiveBatchDestination
{
    private static readonly TimeSpan Window = TimeSpan.FromSeconds(60);
    private (string? Folder, DateTimeOffset Until)? _answer;

    /// <summary>
    /// The answer already given for this run: a folder, or null when the files stay where they are. False when
    /// the user must be asked. Reading it extends the run, so a slow share stays together.
    /// </summary>
    public bool TryGet(DateTimeOffset now, out string? folder)
    {
        folder = null;
        if (_answer is not { } answer || now >= answer.Until) return false;
        folder = answer.Folder;
        Record(folder, now);
        return true;
    }

    public void Record(string? folder, DateTimeOffset now) => _answer = (folder, now + Window);
}
