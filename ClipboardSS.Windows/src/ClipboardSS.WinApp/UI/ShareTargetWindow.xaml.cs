using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using ClipboardSS.Core.Sync;

namespace ClipboardSS.App.UI;

public partial class ShareTargetWindow : Wpf.Ui.Controls.FluentWindow
{
    private readonly AppModel _model;
    private readonly TaskCompletionSource<Guid?> _choice = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly ObservableCollection<DeviceRow> _targets = [];
    private bool _finishing;

    public ShareTargetWindow(AppModel model, IReadOnlyList<string> paths)
    {
        InitializeComponent();
        _model = model;
        FilesText.Text = paths.Count == 1
            ? $"{Path.GetFileName(paths[0])}"
            : $"{paths.Count} files: {string.Join(", ", paths.Select(Path.GetFileName))}";
        TargetList.ItemsSource = _targets;
        _model.DevicesChanged += Model_OnDevicesChanged;
        Closing += OnClosing;
        RefreshTargets();
    }

    public event EventHandler? PairingRequested;

    public Task<Guid?> ChooseAsync()
    {
        Show();
        Activate();
        return _choice.Task;
    }

    /// <summary>Every device that is not paused. One that is offline can be chosen too: sending looks for it again.</summary>
    public static IReadOnlyList<DeviceSnapshot> Targets(DevicesSnapshot snapshot) =>
        snapshot.Devices.Where(device => device.Device.Connected).ToArray();

    private void Model_OnDevicesChanged(object? sender, EventArgs args) => RefreshTargets();

    private void RefreshTargets()
    {
        var snapshot = _model.Devices.Snapshot();
        _targets.Show(Targets(snapshot), device => device.Device.Id, snapshot.At);
        EmptyPanel.Visibility = _targets.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void Target_OnClick(object sender, RoutedEventArgs args)
    {
        if (sender is Button { Tag: Guid id }) Finish(id);
    }

    private void Pair_OnClick(object sender, RoutedEventArgs args) => PairingRequested?.Invoke(this, EventArgs.Empty);
    private void Cancel_OnClick(object sender, RoutedEventArgs args) => Finish(null);

    private void Finish(Guid? id)
    {
        if (_finishing) return;
        _finishing = true;
        _model.DevicesChanged -= Model_OnDevicesChanged;
        _choice.TrySetResult(id);
        Close();
    }

    private void OnClosing(object? sender, CancelEventArgs args)
    {
        if (!_finishing)
        {
            _finishing = true;
            _model.DevicesChanged -= Model_OnDevicesChanged;
            _choice.TrySetResult(null);
        }
    }
}
