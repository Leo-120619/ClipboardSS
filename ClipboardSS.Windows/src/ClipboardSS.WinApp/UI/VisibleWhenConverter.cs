using System.Globalization;
using System.Windows;
using System.Windows.Data;

namespace ClipboardSS.App.UI;

/// <summary>Shows an element only while the bound value is there: not null, false or an empty text.</summary>
public sealed class VisibleWhenConverter : IValueConverter
{
    public object Convert(object? value, Type targetType, object? parameter, CultureInfo culture) =>
        value is null or false or "" ? Visibility.Collapsed : Visibility.Visible;

    public object ConvertBack(object? value, Type targetType, object? parameter, CultureInfo culture) =>
        throw new NotSupportedException();
}
