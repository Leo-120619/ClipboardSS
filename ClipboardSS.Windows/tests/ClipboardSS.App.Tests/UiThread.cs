using System.Diagnostics;
using System.Windows.Threading;

namespace ClipboardSS.App.Tests;

/// <summary>The thread all windows live on, with the app's styles. WPF allows only one of these per process.</summary>
internal static class UiThread
{
    private static readonly Lazy<Dispatcher> Shared = new(Start);
    private static readonly SemaphoreSlim Turn = new(1, 1);
    private static readonly StringWriter BindingErrors = new();

    /// <summary>Runs one test at a time: they share the app's theme and its main window.</summary>
    public static async Task RunAsync(Func<Task> action)
    {
        await Turn.WaitAsync();
        try { await Shared.Value.InvokeAsync(action).Task.Unwrap(); }
        finally { Turn.Release(); }
    }

    /// <summary>What did not find its value since the last call: WPF only writes that to a log.</summary>
    public static string TakeBindingErrors()
    {
        var errors = BindingErrors.ToString();
        BindingErrors.GetStringBuilder().Clear();
        return errors;
    }

    private static Dispatcher Start()
    {
        var ready = new TaskCompletionSource<Dispatcher>();
        var thread = new Thread(() =>
        {
            try
            {
                var dispatcher = Dispatcher.CurrentDispatcher;
                // Creating the app also asks for it to be started: with its server, tray icon and hot keys.
                static void DontStart(object sender, DispatcherHookEventArgs args) => args.Operation.Abort();
                dispatcher.Hooks.OperationPosted += DontStart;
                var app = new App();
                dispatcher.Hooks.OperationPosted -= DontStart;
                app.InitializeComponent();
                PresentationTraceSources.Refresh();
                PresentationTraceSources.DataBindingSource.Switch.Level = SourceLevels.Error;
                PresentationTraceSources.DataBindingSource.Listeners.Add(new TextWriterTraceListener(BindingErrors));
                ready.SetResult(dispatcher);
            }
            catch (Exception exception)
            {
                ready.SetException(exception);
                return;
            }
            Dispatcher.Run();
        }) { IsBackground = true };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        return ready.Task.GetAwaiter().GetResult();
    }
}
