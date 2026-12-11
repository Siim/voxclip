using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace VoxClip.App.Controls;

internal static partial class InputState
{
    internal static bool IsTextFocus(object? element)
    {
        for (var current = element as DependencyObject; current is not null; current = VisualTreeHelper.GetParent(current))
            if (current is TextBox or PasswordBox or AutoSuggestBox or RichEditBox or NumberBox) return true;
        return false;
    }
}
