using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Threading;
using ClipboardSS.App.Settings;
using ClipboardSS.App.Win32;
using ClipboardSS.Core.Models;

namespace ClipboardSS.App.UI;

public partial class MainWindow : Wpf.Ui.Controls.FluentWindow
{
    private readonly AppModel _model;
    private readonly SettingsStore _settings;
    private readonly DispatcherTimer _pollTimer;
    private ClipFilter _filter = ClipFilter.All;
    private bool _allowClose;
    private bool _initialized;
    private IntPtr _windowHandle;
    private string? _projectionKey;
    private long _metadataMinute;
    private string? _scrollAnchor;

    public MainWindow(AppModel model, SettingsStore settings)
    {
        InitializeComponent();
        _model = model;
        _settings = settings;
        DataContext = model;
        SourceInitialized += OnSourceInitialized;
        Loaded += (_, _) => RestoreFrame();
        Closing += OnClosing;
        PreviewKeyDown += OnPreviewKeyDown;
        _model.StateChanged += (_, _) => Dispatcher.Invoke(RefreshView);
        _model.DevicesChanged += (_, _) => RefreshDevicesStatus();
        _model.DevicesRequested += (_, _) => DevicesRequested?.Invoke(this, EventArgs.Empty);
        _model.PropertyChanged += (_, args) =>
        {
            if (args.PropertyName == nameof(AppModel.LastError)) Dispatcher.Invoke(RefreshError);
        };
        _pollTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(750) };
        _pollTimer.Tick += (_, _) =>
        {
            if (!_allowClose) _model.Refresh();
        };
        _pollTimer.Start();
        _initialized = true;
        RefreshView();
        RefreshDevicesStatus();
    }

    public event EventHandler? DevicesRequested;
    public event EventHandler? ScreenTextRequested;
    public event EventHandler? ScreenshotRequested;
    public event EventHandler? PreferencesRequested;

    public void ShowFromTray()
    {
        SetNoActivate(true);
        _model.Refresh();
        if (!IsVisible) Show();
        Topmost = false;
        Topmost = true;
    }

    public void ToggleFromHotKey()
    {
        if (IsVisible) HideToTray();
        else ShowFromTray();
    }

    public void HideToTray()
    {
        Keyboard.ClearFocus();
        SetNoActivate(true);
        SaveFrame();
        Hide();
    }

    public void CloseForExit()
    {
        _allowClose = true;
        _pollTimer.Stop();
        SaveFrame();
        Close();
    }

    private void RefreshView()
    {
        var clips = _model.Store.Clips(SearchBox.Text ?? string.Empty, _filter);
        var projectionKey = string.Join('|', clips.Select(clip =>
            $"{clip.Id:N}:{clip.CreatedAt.UtcDateTime.Ticks}:{clip.IsPinned}:{clip.PreviewText}:{clip.ImagePath}"))
            + $"|{SearchBox.Text}|{_filter}";
        if (_projectionKey != projectionKey)
        {
            _projectionKey = projectionKey;
            _metadataMinute = DateTimeOffset.UtcNow.Ticks / TimeSpan.TicksPerMinute;
            var entries = clips.Select((clip, index) => new ClipListEntry(
                index == 0 ? "LATEST" : "HISTORY",
                clip,
                index == 0)).ToArray();
            var view = new ListCollectionView(entries);
            view.GroupDescriptions.Add(new PropertyGroupDescription(nameof(ClipListEntry.Section)));
            // Pinning or deleting a clip rebuilds the list; keep the reader where they were unless
            // the search, the filter or the latest clip changed.
            var scrollAnchor = $"{(clips.Count > 0 ? clips[0].Id : Guid.Empty):N}|{SearchBox.Text}|{_filter}";
            var scrollViewer = VisualChildren<ScrollViewer>(ClipList).FirstOrDefault();
            var offset = scrollAnchor == _scrollAnchor ? scrollViewer?.VerticalOffset ?? 0 : 0;
            _scrollAnchor = scrollAnchor;
            ClipList.ItemsSource = view;
            if (offset > 0 && scrollViewer is not null)
            {
                ClipList.UpdateLayout();
                scrollViewer.ScrollToVerticalOffset(offset);
            }
            ClipList.Visibility = entries.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
            EmptyState.Visibility = entries.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
        }
        else
        {
            // The list is unchanged, but "5 min. ago" still has to keep counting.
            var minute = DateTimeOffset.UtcNow.Ticks / TimeSpan.TicksPerMinute;
            if (minute != _metadataMinute)
            {
                _metadataMinute = minute;
                foreach (var card in VisualChildren<ClipCardControl>(ClipList)) card.RefreshMetadata();
            }
        }
        SearchPlaceholder.Visibility = string.IsNullOrEmpty(SearchBox.Text) ? Visibility.Visible : Visibility.Collapsed;
        RefreshError();
    }

    private void RefreshDevicesStatus()
    {
        var summary = DevicesSummary.For(_model.Devices.Snapshot());
        DevicesStatus.DataContext = summary;
        // The whole text, for when it does not fit.
        DevicesStatus.ToolTip = summary.Text;
    }

    private void RefreshError()
    {
        ErrorText.Text = _model.LastError ?? string.Empty;
        ErrorBanner.Visibility = string.IsNullOrWhiteSpace(_model.LastError)
            ? Visibility.Collapsed
            : Visibility.Visible;
    }

    private void OnSourceInitialized(object? sender, EventArgs args)
    {
        _windowHandle = new WindowInteropHelper(this).Handle;
        var style = NativeMethods.GetWindowLong(_windowHandle, NativeMethods.GwlExStyle);
        NativeMethods.SetWindowLong(
            _windowHandle,
            NativeMethods.GwlExStyle,
            style | NativeMethods.WsExToolWindow | NativeMethods.WsExNoActivate);
        // Follow Windows when the user switches between light and dark while the app is running.
        Wpf.Ui.Appearance.SystemThemeWatcher.Watch(this);
    }

    private void SetNoActivate(bool noActivate)
    {
        if (_windowHandle == IntPtr.Zero) return;
        var style = NativeMethods.GetWindowLong(_windowHandle, NativeMethods.GwlExStyle);
        var next = noActivate
            ? style | NativeMethods.WsExNoActivate
            : style & ~NativeMethods.WsExNoActivate;
        NativeMethods.SetWindowLong(_windowHandle, NativeMethods.GwlExStyle, next);
    }

    private void SearchBox_OnPreviewMouseDown(object sender, MouseButtonEventArgs args)
    {
        SetNoActivate(false);
        Dispatcher.BeginInvoke(() =>
        {
            Activate();
            SearchBox.Focus();
        }, DispatcherPriority.Input);
    }

    private void SearchBox_OnLostKeyboardFocus(object sender, KeyboardFocusChangedEventArgs args) =>
        SetNoActivate(true);

    private void SearchBox_OnTextChanged(object sender, TextChangedEventArgs args)
    {
        if (_initialized) RefreshView();
    }

    private void Filter_OnChecked(object sender, RoutedEventArgs args)
    {
        if (sender is RadioButton { Tag: string tag } && Enum.TryParse<ClipFilter>(tag, out var filter))
            _filter = filter;
        if (IsLoaded) RefreshView();
    }

    private void OnPreviewKeyDown(object sender, KeyEventArgs args)
    {
        if (args.Key == Key.Escape)
        {
            args.Handled = true;
            Keyboard.ClearFocus();
            SetNoActivate(true);
            HideToTray();
        }
    }

    private void OnClosing(object? sender, CancelEventArgs args)
    {
        if (_allowClose) return;
        args.Cancel = true;
        HideToTray();
    }

    private void RestoreFrame()
    {
        var frame = _settings.Current.MainWindowFrame;
        if (frame is null)
        {
            Left = SystemParameters.WorkArea.Left + ((SystemParameters.WorkArea.Width - ActualWidth) / 2);
            Top = SystemParameters.WorkArea.Top + ((SystemParameters.WorkArea.Height - ActualHeight) / 2);
            return;
        }
        Width = Math.Max(MinWidth, frame.Width);
        Height = Math.Max(MinHeight, frame.Height);
        Left = Math.Clamp(frame.Left, SystemParameters.VirtualScreenLeft, SystemParameters.VirtualScreenLeft + SystemParameters.VirtualScreenWidth - 100);
        Top = Math.Clamp(frame.Top, SystemParameters.VirtualScreenTop, SystemParameters.VirtualScreenTop + SystemParameters.VirtualScreenHeight - 100);
    }

    private void SaveFrame()
    {
        if (!IsLoaded || WindowState == WindowState.Minimized) return;
        var bounds = RestoreBounds;
        _settings.Update(current => current with
        {
            MainWindowFrame = new WindowFrame(bounds.Left, bounds.Top, bounds.Width, bounds.Height),
        });
    }

    private void Header_OnMouseLeftButtonDown(object sender, MouseButtonEventArgs args)
    {
        if (args.ButtonState != MouseButtonState.Pressed) return;
        try { DragMove(); }
        catch (InvalidOperationException) { /* the button was released before the drag began */ }
    }

    private void Close_OnClick(object sender, RoutedEventArgs args) => HideToTray();
    private void DismissError_OnClick(object sender, RoutedEventArgs args) => _model.ClearError();

    private static IEnumerable<T> VisualChildren<T>(DependencyObject root) where T : DependencyObject
    {
        for (var index = 0; index < System.Windows.Media.VisualTreeHelper.GetChildrenCount(root); index++)
        {
            var child = System.Windows.Media.VisualTreeHelper.GetChild(root, index);
            if (child is T match) yield return match;
            else foreach (var nested in VisualChildren<T>(child)) yield return nested;
        }
    }

    private void Devices_OnClick(object sender, RoutedEventArgs args) => DevicesRequested?.Invoke(this, EventArgs.Empty);
    private void Window_OnDragOver(object sender, DragEventArgs args)
    {
        args.Effects = args.Data.GetDataPresent(DataFormats.FileDrop) ? DragDropEffects.Copy : DragDropEffects.None;
        args.Handled = true;
    }

    private async void Window_OnDrop(object sender, DragEventArgs args)
    {
        if (args.Data.GetData(DataFormats.FileDrop) is not string[] paths) return;
        await _model.HandleDroppedFilesAsync(paths);
    }
    private void ScreenText_OnClick(object sender, RoutedEventArgs args) => ScreenTextRequested?.Invoke(this, EventArgs.Empty);
    private void Screenshot_OnClick(object sender, RoutedEventArgs args) => ScreenshotRequested?.Invoke(this, EventArgs.Empty);
    private void Preferences_OnClick(object sender, RoutedEventArgs args) => PreferencesRequested?.Invoke(this, EventArgs.Empty);
    private void Card_OnCopyRequested(ClipItem clip) => _model.Copy(clip);
    private void Card_OnPinRequested(ClipItem clip) => _model.SetPinned(clip, !clip.IsPinned);
    private void Card_OnDeleteRequested(ClipItem clip) => _model.Delete(clip);
    private void Card_OnSinglePasteRequested(ClipItem clip) => _model.Paste(clip, PasteMode.KeepWindowOpen);
    private void Card_OnDoublePasteRequested(ClipItem clip) => _model.Paste(clip, PasteMode.CloseWindow);

    private sealed record ClipListEntry(string Section, ClipItem Clip, bool IsProminent)
    {
        /// <summary>What a screen reader calls it.</summary>
        public override string ToString() => Clip.PreviewText;
    }
}
