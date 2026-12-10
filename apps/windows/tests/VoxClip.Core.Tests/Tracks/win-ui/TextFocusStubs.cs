namespace Microsoft.UI.Xaml
{
    internal class DependencyObject
    {
        internal DependencyObject? Parent { get; init; }
    }
}

namespace Microsoft.UI.Xaml.Controls
{
    internal sealed class TextBox : DependencyObject;
    internal sealed class PasswordBox : DependencyObject;
    internal sealed class AutoSuggestBox : DependencyObject;
    internal sealed class RichEditBox : DependencyObject;
    internal sealed class NumberBox : DependencyObject;
}

namespace Microsoft.UI.Xaml.Media
{
    internal static class VisualTreeHelper
    {
        internal static DependencyObject? GetParent(DependencyObject element) => element.Parent;
    }
}
