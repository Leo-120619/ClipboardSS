using System.ComponentModel;
using System.Runtime.InteropServices;
using ClipboardSS.App.UI;

namespace ClipboardSS.App.Win32;

/// <summary>Pastes into the window of another app that was in front last.</summary>
public sealed class PasteInjector : IDisposable
{
    private const uint EventSystemForeground = 0x0003;
    private const uint WinEventSkipOwnProcess = 0x0002;
    private const uint InputKeyboard = 1;
    private const uint KeyEventKeyUp = 0x0002;
    private const ushort VkControl = 0x11;
    private const ushort VkV = 0x56;
    private const int SwRestore = 9;

    /// <summary>
    /// The desktop, the taskbar with its flyouts, the Start menu, search, and the Alt+Tab list. On the way to
    /// ClipboardSS they come to the front, but nobody pastes there.
    /// </summary>
    private static readonly HashSet<string> ShellWindows =
    [
        "Progman", "WorkerW", "Shell_TrayWnd", "Shell_SecondaryTrayWnd", "NotifyIconOverflowWindow",
        "TopLevelWindowForOverflowXamlIsland", "XamlExplorerHostIslandWindow", "MultitaskingViewFrame",
        "Windows.UI.Core.CoreWindow",
    ];

    /// <summary>Kept here because Windows calls it for as long as the hook lives.</summary>
    private readonly NativeMethods.WinEventCallback _foregroundChanged;
    private readonly IntPtr _hook;
    private IntPtr _targetWindow;

    /// <summary>Must be created and used on a thread with a message loop.</summary>
    public PasteInjector()
    {
        _foregroundChanged = (_, _, window, _, _, _, _) => Remember(window);
        _hook = NativeMethods.SetWinEventHook(
            EventSystemForeground, EventSystemForeground, IntPtr.Zero, _foregroundChanged, 0, 0, WinEventSkipOwnProcess);
        RememberForegroundWindow();
    }

    public void Dispose() => _ = NativeMethods.UnhookWinEvent(_hook);

    public void RememberForegroundWindow() => Remember(NativeMethods.GetForegroundWindow());

    private void Remember(IntPtr window)
    {
        if (!NativeMethods.IsWindow(window)) return;
        _ = NativeMethods.GetWindowThreadProcessId(window, out var processId);
        if (processId == (uint)Environment.ProcessId || ShellWindows.Contains(NativeMethods.GetClassName(window))) return;
        _targetWindow = window;
    }

    public async Task PasteAsync(
        MainWindow window,
        PasteRequest request,
        CancellationToken cancellationToken = default)
    {
        // ClipboardSS does not take the focus, so the app in front may have changed since it was opened.
        RememberForegroundWindow();
        var target = _targetWindow;
        if (!NativeMethods.IsWindow(target))
        {
            throw new InvalidOperationException(
                "ClipboardSS no longer has a valid target window. Focus the destination app, then open ClipboardSS with its shortcut and try again.");
        }

        await window.Dispatcher.InvokeAsync(window.HideToTray);
        try
        {
            // It would also shrink a maximized window.
            if (NativeMethods.IsIconic(target)) _ = NativeMethods.ShowWindowAsync(target, SwRestore);
            if (NativeMethods.GetForegroundWindow() != target) _ = NativeMethods.SetForegroundWindow(target);
            await Task.Delay(TimeSpan.FromMilliseconds(150), cancellationToken);
            if (NativeMethods.GetForegroundWindow() != target)
            {
                throw new InvalidOperationException(
                    "Windows would not return focus to the destination app. Focus it manually, reopen ClipboardSS with the hotkey, and try again.");
            }

            var inputs = new[]
            {
                KeyboardInput(VkControl, keyUp: false),
                KeyboardInput(VkV, keyUp: false),
                KeyboardInput(VkV, keyUp: true),
                KeyboardInput(VkControl, keyUp: true),
            };
            var sent = SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<Input>());
            if (sent != (uint)inputs.Length)
            {
                var error = Marshal.GetLastWin32Error();
                throw new Win32Exception(
                    error,
                    "Windows blocked the paste. ClipboardSS cannot inject input into an elevated application; run both apps at the same privilege level.");
            }
        }
        finally
        {
            if (request.Mode == PasteMode.KeepWindowOpen)
            {
                await Task.Delay(TimeSpan.FromMilliseconds(150), CancellationToken.None);
                await window.Dispatcher.InvokeAsync(window.ShowFromTray);
            }
        }
    }

    private static Input KeyboardInput(ushort virtualKey, bool keyUp) => new()
    {
        Type = InputKeyboard,
        Data = new InputUnion
        {
            Keyboard = new KeyboardInputData
            {
                VirtualKey = virtualKey,
                Flags = keyUp ? KeyEventKeyUp : 0,
            },
        },
    };

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint SendInput(uint inputCount, Input[] inputs, int size);
}
