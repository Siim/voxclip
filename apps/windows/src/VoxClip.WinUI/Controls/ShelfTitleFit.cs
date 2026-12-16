using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using VoxClip.App.ViewModels;
using Windows.Foundation;

namespace VoxClip.App.Controls;

/// <summary>
/// A Library row title cut in the middle to its real column (design.md §3.4). Set <c>ShelfTitleFit.Text</c> instead of
/// <c>Text</c>: the block cuts again whenever its width changes, as when Cancel takes space, and never trims its end itself.
/// </summary>
public static class ShelfTitleFit
{
    /// <summary>The whole title to cut.</summary>
    public static readonly DependencyProperty TextProperty = DependencyProperty.RegisterAttached("Text", typeof(string), typeof(ShelfTitleFit),
        new PropertyMetadata(null, (sender, _) => { if (sender is TextBlock block) Attach(block); }));
    private static readonly DependencyProperty AttachedProperty = DependencyProperty.RegisterAttached("Attached", typeof(bool), typeof(ShelfTitleFit),
        new PropertyMetadata(false));

    /// <summary>Gets the whole title.</summary>
    public static string? GetText(DependencyObject target) => (string?)target.GetValue(TextProperty);
    /// <summary>Sets the whole title and cuts it to the block's width.</summary>
    public static void SetText(DependencyObject target, string? value) => target.SetValue(TextProperty, value);

    private static void Attach(TextBlock block)
    {
        if (!(bool)block.GetValue(AttachedProperty))
        {
            block.SetValue(AttachedProperty, true);
            block.TextTrimming = TextTrimming.None;
            block.TextWrapping = TextWrapping.NoWrap;
            block.SizeChanged += (_, args) => { if (args.NewSize.Width != args.PreviousSize.Width) Fit(block); };
        }
        Fit(block);
    }

    private static void Fit(TextBlock block)
    {
        var text = GetText(block) ?? "";
        var width = block.ActualWidth;
        if (width <= 0)
        {
            block.Text = text;
            return;
        }
        var probe = new TextBlock { FontSize = block.FontSize, FontFamily = block.FontFamily, FontWeight = block.FontWeight, TextWrapping = TextWrapping.NoWrap };
        block.Text = ShelfText.Fit(text, width, candidate =>
        {
            probe.Text = candidate;
            probe.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
            return probe.DesiredSize.Width;
        });
    }
}
