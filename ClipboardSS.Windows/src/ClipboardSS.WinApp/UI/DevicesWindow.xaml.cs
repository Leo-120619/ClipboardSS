using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Threading;
using ClipboardSS.App.Pairing;
using ClipboardSS.Core.Models;
using Microsoft.Win32;

namespace ClipboardSS.App.UI;

/// <summary>
/// The paired devices with their connection and what was last exchanged with each, then a list of recent
/// activity. Adding a device takes the place of all that until it is done.
/// </summary>
public partial class DevicesWindow : Wpf.Ui.Controls.FluentWindow
{
    private const int ShortActivityCount = 8;
    private const int CodeLength = 6;
    private readonly AppModel _model;
    private readonly ObservableCollection<DeviceRow> _devices = [];
    private readonly ObservableCollection<ActivityRow> _activity = [];
    private readonly ObservableCollection<PeerRow> _peers = [];
    /// <summary>Keeps "5 min. ago" right while the window is open.</summary>
    private readonly DispatcherTimer _timesTimer = new() { Interval = TimeSpan.FromSeconds(10) };
    private readonly DispatcherTimer _codeTimer = new() { Interval = TimeSpan.FromSeconds(1) };
    private readonly DispatcherTimer _pairedTimer = new() { Interval = TimeSpan.FromSeconds(6) };
    private bool _showAllActivity;
    private bool _joining;
    private bool _allowClose;

    public DevicesWindow(AppModel model)
    {
        InitializeComponent();
        _model = model;
        DeviceList.ItemsSource = _devices;
        ActivityList.ItemsSource = _activity;
        PeerList.ItemsSource = _peers;
        LocalNameText.Text = _model.PairingCoordinator.Identity.Name;
        ShowCodeHint.Text =
            $"On the other device, choose to add a device, pick \u201C{_model.PairingCoordinator.Identity.Name}\u201D and enter this code. "
            + "Both must be on the same Wi-Fi.";

        _model.DevicesChanged += (_, _) => RefreshDevices();
        // Raised from timer and server threads: the hosted code ended (spent or expired), or a
        // number to compare appeared, changed or went away.
        _model.PairingStateChanged += (_, _) => Dispatcher.BeginInvoke(RefreshPairing);
        _model.DevicePaired += ShowPaired;
        _model.PropertyChanged += (_, args) =>
        {
            if (args.PropertyName == nameof(AppModel.LastError)) Dispatcher.BeginInvoke(RefreshError);
        };
        _timesTimer.Tick += (_, _) => RefreshDevices();
        _codeTimer.Tick += (_, _) => RefreshPairing();
        _pairedTimer.Tick += (_, _) => HidePaired();
        IsVisibleChanged += (_, _) =>
        {
            _timesTimer.IsEnabled = IsVisible;
            _codeTimer.IsEnabled = IsVisible && AddView.IsVisible;
            if (IsVisible) RefreshDevices();
        };
        Closing += OnClosing;
        RefreshError();
        RefreshPairing();
    }

    public void ShowFromTray(Window? owner = null)
    {
        Owner = owner?.IsVisible == true ? owner : null;
        Show();
        Activate();
    }

    public void CloseForExit()
    {
        _allowClose = true;
        Close();
    }

    // Devices and activity

    private void RefreshDevices()
    {
        if (!IsVisible) return;
        var snapshot = _model.Devices.Snapshot();
        SyncSwitch.IsChecked = !snapshot.IsSyncPaused;
        SyncText.Text = snapshot.IsSyncPaused ? "Sync paused" : "Sync on";
        LocalNoteText.Text = snapshot.IsSyncPaused
            ? "Nothing is sent or received until you turn sync back on."
            : _model.ReceiveDestinationNote;

        _devices.Show(snapshot.Devices, device => device.Device.Id, snapshot.At);
        NoDevicesCard.Visibility = VisibleIf(_devices.Count == 0);
        AddButton.Visibility = VisibleIf(_devices.Count > 0);

        var finished = snapshot.Activity.Where(entry => !entry.IsActive).ToArray();
        _activity.Show(_showAllActivity ? finished : finished.Take(ShortActivityCount).ToArray(), entry => entry.Id, snapshot.At);
        ActivitySection.Visibility = VisibleIf(finished.Length > 0);
        ShowAllButton.Content = $"Show all {finished.Length}";
        ShowAllButton.Visibility = VisibleIf(_activity.Count < finished.Length);
    }

    private void RefreshError()
    {
        ErrorText.Text = AddErrorText.Text = _model.LastError ?? "";
        ErrorBanner.Visibility = AddErrorText.Visibility = VisibleIf(!string.IsNullOrEmpty(_model.LastError));
    }

    private void DismissError_OnClick(object sender, RoutedEventArgs args) => _model.ClearError();
    private void SyncSwitch_OnClick(object sender, RoutedEventArgs args) => _model.IsSyncPaused = SyncSwitch.IsChecked != true;
    private void ClearActivity_OnClick(object sender, RoutedEventArgs args) => _model.Devices.ClearActivity();

    private void ShowAll_OnClick(object sender, RoutedEventArgs args)
    {
        _showAllActivity = true;
        RefreshDevices();
    }

    private void Resume_OnClick(object sender, RoutedEventArgs args) =>
        Run(() => _model.Devices.SetDevicePausedAsync(RowOf<DeviceRow>(sender).Id, false));

    private void Pause_OnClick(object sender, RoutedEventArgs args) =>
        Run(() => _model.Devices.SetDevicePausedAsync(RowOf<DeviceRow>(sender).Id, true));

    private void Check_OnClick(object sender, RoutedEventArgs args) =>
        Run(() => _model.Devices.CheckDeviceAsync(RowOf<DeviceRow>(sender).Id));

    private void Unpair_OnClick(object sender, RoutedEventArgs args)
    {
        var device = RowOf<DeviceRow>(sender);
        Run(() => ConfirmUnpairAsync(device.Id, device.Name));
    }

    private void SendFile_OnClick(object sender, RoutedEventArgs args)
    {
        var device = RowOf<DeviceRow>(sender);
        var picker = new OpenFileDialog { Title = $"Send to {device.Name}", CheckFileExists = true, Multiselect = true };
        if (picker.ShowDialog(this) == true) Run(() => _model.Devices.SendFilesAsync(picker.FileNames, device.Id));
    }

    private void SendFolder_OnClick(object sender, RoutedEventArgs args)
    {
        var device = RowOf<DeviceRow>(sender);
        var picker = new OpenFolderDialog { Title = $"Send to {device.Name}" };
        if (picker.ShowDialog(this) == true) Run(() => _model.Devices.SendFilesAsync([picker.FolderName], device.Id));
    }

    private void CancelTransfer_OnClick(object sender, RoutedEventArgs args) =>
        Run(() => _model.Devices.CancelTransferAsync(RowOf<TransferRow>(sender).Id));

    private void ShowInFolder_OnClick(object sender, RoutedEventArgs args)
    {
        var path = RowOf<ActivityRow>(sender).SavedPath;
        if (string.IsNullOrEmpty(path)) return;
        var folder = Path.GetDirectoryName(path);
        if (!Directory.Exists(folder))
        {
            // Explorer would open Documents.
            _model.ReportError("The file is no longer there.");
            return;
        }
        try
        {
            // The file may have been moved since; its folder is still the best place to look.
            var arguments = File.Exists(path) ? $"/select,\"{path}\"" : $"\"{folder}\"";
            Process.Start(new ProcessStartInfo("explorer.exe", arguments) { UseShellExecute = true });
        }
        catch (Exception exception)
        {
            _model.ReportError($"Could not open the folder: {exception.Message}");
        }
    }

    private void More_OnClick(object sender, RoutedEventArgs args)
    {
        var device = RowOf<DeviceRow>(sender);
        var menu = new ContextMenu { PlacementTarget = (UIElement)sender, Placement = PlacementMode.Bottom };
        if (device.Address is { } address) menu.Items.Add(new MenuItem { Header = address, IsEnabled = false });
        Add("Unpair\u2026", () => ConfirmUnpairAsync(device.Id, device.Name));
        menu.IsOpen = true;

        void Add(string text, Func<Task> action)
        {
            var item = new MenuItem { Header = text };
            item.Click += (_, _) => Run(action);
            menu.Items.Add(item);
        }
    }

    private async Task ConfirmUnpairAsync(Guid id, string name)
    {
        var question = new Wpf.Ui.Controls.MessageBox
        {
            Title = $"Unpair {name}?",
            Content = new TextBlock
            {
                Text = "Nothing more is sent to it or received from it, and its activity is removed from the list. "
                    + $"Unpair this device on {name} too. To sync again, pair them again.",
                TextWrapping = TextWrapping.Wrap,
                MaxWidth = 380,
            },
            PrimaryButtonText = "Unpair",
            PrimaryButtonAppearance = Wpf.Ui.Controls.ControlAppearance.Danger,
            CloseButtonText = "Cancel",
            Owner = this,
        };
        if (await question.ShowDialogAsync() == Wpf.Ui.Controls.MessageBoxResult.Primary) await _model.Devices.UnpairAsync(id);
    }

    // Adding a device

    private PairingComparison? Comparison => _model.PairingCoordinator.HostComparison ?? _model.PairingCoordinator.JoinComparison;

    private void Add_OnClick(object sender, RoutedEventArgs args)
    {
        _model.ClearError();
        HidePaired();
        EnterCodeChoice.IsChecked = true;
        SetAdding(true);
        Run(() => _model.ScanForDevicesAsync());
        JoinCodeText.Focus();
    }

    private void Back_OnClick(object sender, RoutedEventArgs args) => StopAdding();

    /// <summary>A code nobody can see any more must not keep working.</summary>
    private void StopAdding()
    {
        _model.StopHostingCode();
        _model.CancelJoin();
        _model.ClearError();
        SetAdding(false);
    }

    private void SetAdding(bool adding)
    {
        JoinCodeText.Clear();
        AddView.Visibility = VisibleIf(adding);
        DevicesView.Visibility = VisibleIf(!adding);
        _codeTimer.IsEnabled = adding && IsVisible;
        RefreshPairing();
    }

    private void ShowPaired(PairedDevice device)
    {
        if (AddView.Visibility == Visibility.Visible) SetAdding(false);
        PairedText.Text = $"Paired with {device.Name}.";
        PairedBanner.Visibility = Visibility.Visible;
        DevicesView.ScrollToTop();
        _pairedTimer.Stop();
        _pairedTimer.Start();
    }

    private void HidePaired()
    {
        _pairedTimer.Stop();
        PairedBanner.Visibility = Visibility.Collapsed;
    }

    /// <summary>Shows the number to compare, or else the hosted code (until it is spent or expired) or the devices nearby.</summary>
    private void RefreshPairing()
    {
        var coordinator = _model.PairingCoordinator;
        var comparison = Comparison;
        ComparisonPanel.Visibility = VisibleIf(comparison is not null);
        CodePanel.Visibility = VisibleIf(comparison is null);
        BackButton.Visibility = VisibleIf(comparison is null);
        if (comparison is not null)
        {
            ComparisonNamesText.Text = $"{coordinator.Identity.Name} \u2194 {comparison.DeviceName}";
            ComparisonHintText.Text = $"Check that {comparison.DeviceName} shows the same number:";
            ComparisonCodeText.Text = comparison.ConfirmCode;
            ComparisonWaitingText.Text = $"Waiting for {comparison.DeviceName} to confirm\u2026";
            ComparisonWaitingText.Visibility = VisibleIf(comparison.LocalConfirmed);
            ConfirmComparisonButton.IsEnabled = !comparison.LocalConfirmed;
            return;
        }

        var showingCode = ShowCodeChoice.IsChecked == true;
        EnterCodePanel.Visibility = VisibleIf(!showingCode);
        ShowCodePanel.Visibility = VisibleIf(showingCode);

        var code = coordinator.HostCode;
        HostCodeText.Text = code ?? "";
        var left = coordinator.HostCodeExpiry - DateTimeOffset.UtcNow;
        HostCodeExpiryText.Text = left > TimeSpan.Zero ? $"Expires in {left:m\\:ss}" : "";
        if (code is null) HostCodeExpiryText.Text = "The code is no longer valid.";
        HostCodeText.Visibility = VisibleIf(code is not null);
        NewCodeButton.Visibility = VisibleIf(code is null);

        _peers.Show(_model.PairingCandidates, peer => peer.Id, DateTimeOffset.UtcNow);
        // The only one found is the one to pair with.
        if (_peers.Count == 1) _peers[0].Select();
        NoPeersText.Visibility = VisibleIf(_peers.Count == 0);
        NoPeersText.Text = _model.IsScanning
            ? "Looking for devices\u2026"
            : "No unpaired device found. Check that ClipboardSS is open on it, then scan again.";
        ScanButton.IsEnabled = !_model.IsScanning;
        ScanButton.Content = _model.IsScanning ? "Scanning\u2026" : "Scan again";
        RefreshJoinButton();
    }

    private void RefreshJoinButton()
    {
        JoinButton.Content = _joining ? "Connecting\u2026" : "Pair";
        JoinButton.IsEnabled = !_joining && JoinCodeText.Text.Length == CodeLength && _peers.Any(peer => peer.IsSelected);
    }

    private void PairingRole_OnClick(object sender, RoutedEventArgs args)
    {
        _model.ClearError();
        _model.CancelJoin();
        if (ShowCodeChoice.IsChecked == true) _model.ShowPairingCode();
        else _model.StopHostingCode();
        RefreshPairing();
    }

    private void NewCode_OnClick(object sender, RoutedEventArgs args) => _model.ShowPairingCode();
    private void Scan_OnClick(object sender, RoutedEventArgs args) => Run(() => _model.ScanForDevicesAsync());
    private void Peer_OnClick(object sender, RoutedEventArgs args) => RefreshJoinButton();

    private void JoinCodeText_OnTextChanged(object sender, TextChangedEventArgs args)
    {
        // Takes a code pasted as "123 456" as well.
        var digits = string.Concat(JoinCodeText.Text.Where(char.IsAsciiDigit).Take(CodeLength));
        if (digits != JoinCodeText.Text)
        {
            JoinCodeText.Text = digits;
            JoinCodeText.CaretIndex = digits.Length;
        }
        RefreshJoinButton();
    }

    private void Join_OnClick(object sender, RoutedEventArgs args) => Run(async () =>
    {
        if (_peers.FirstOrDefault(peer => peer.IsSelected) is not { } peer) return;
        _joining = true;
        RefreshJoinButton();
        try
        {
            if (await _model.JoinWithCodeAsync(JoinCodeText.Text, peer.Value)) JoinCodeText.Clear();
        }
        finally
        {
            _joining = false;
            RefreshPairing();
        }
    });

    private void ConfirmComparison_OnClick(object sender, RoutedEventArgs args)
    {
        if (_model.PairingCoordinator.HostComparison is not null) _model.ConfirmHostedPairing();
        else Run(() => _model.ConfirmJoinAsync());
    }

    private void CancelComparison_OnClick(object sender, RoutedEventArgs args)
    {
        if (_model.PairingCoordinator.HostComparison is not null) _model.CancelHostedPairing();
        else _model.CancelJoin();
    }

    // Shared

    /// <summary>Runs what a button started. Whatever goes wrong belongs in the banner, not in a crash.</summary>
    private async void Run(Func<Task> action)
    {
        try { await action(); }
        catch (Exception exception) { _model.ReportError(exception.Message); }
    }

    private static T RowOf<T>(object sender) => (T)((FrameworkElement)sender).DataContext;
    private static Visibility VisibleIf(bool visible) => visible ? Visibility.Visible : Visibility.Collapsed;

    private void OnClosing(object? sender, CancelEventArgs args)
    {
        if (_allowClose) return;
        args.Cancel = true;
        StopAdding();
        Hide();
    }
}
