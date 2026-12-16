using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Data;
using Microsoft.UI.Xaml.Input;
using Windows.System;
using VoxClip.App.ViewModels;

namespace VoxClip.App.Controls;

public sealed partial class ExplorerGrip : ContentControl
{
    internal double PaneWidth { get; set; } = 224;
    internal Action<double>? ResizePane { get; set; }
    protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this);
    private sealed class Peer(ExplorerGrip owner) : FrameworkElementAutomationPeer(owner), IRangeValueProvider
    {
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Separator;
        protected override object GetPatternCore(PatternInterface pattern) => pattern == PatternInterface.RangeValue ? this : base.GetPatternCore(pattern);
        public double Maximum => 320;
        public double Minimum => 220;
        public double LargeChange => 10;
        public double SmallChange => 1;
        public bool IsReadOnly => !owner.IsTabStop;
        public double Value => owner.PaneWidth;
        public void SetValue(double value) => owner.ResizePane?.Invoke(value);
    }
}

public sealed partial class ExplorerPane : ListView
{
    internal Action<bool>? SetRecentExpanded { get; set; }
    internal Action<string, bool>? SetActivityExpanded { get; set; }
    internal Action? CloseRepair { get; set; }
    public bool IsPaneOpen
    {
        get => Visibility == Visibility.Visible;
        set => Visibility = value ? Visibility.Visible : Visibility.Collapsed;
    }

    public ExplorerPane()
    {
        SelectionMode = ListViewSelectionMode.Single;
        IsItemClickEnabled = true;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        ChoosingItemContainer += (_, args) =>
        {
            var container = args.Item is SidebarRow { Kind: SidebarKind.RecentHeader or SidebarKind.ActivityHeader } header
                ? new RecentDisclosure(header, value =>
                {
                    if (header.Kind == SidebarKind.ActivityHeader) SetActivityExpanded?.Invoke(header.Key, value);
                    else SetRecentExpanded?.Invoke(value);
                })
                : args.ItemContainer is RecentDisclosure ? new ListViewItem() : args.ItemContainer ?? new ListViewItem();
            container.HorizontalContentAlignment = HorizontalAlignment.Stretch;
            container.Padding = new Thickness(8, 0, 8, 0);
            container.MinHeight = 28;
            container.ContextFlyout = null;
            if (args.Item is SidebarRow row)
            {
                container.IsTabStop = IsDestination(row) || row.Kind == SidebarKind.Project;
                container.SetBinding(IsEnabledProperty, new Binding { Source = row, Path = new PropertyPath(nameof(SidebarRow.IsEnabled)), Mode = BindingMode.OneWay });
                container.SetBinding(AutomationProperties.NameProperty, new Binding { Source = (object?)row.Recent ?? row,
                    Path = new PropertyPath(row.Recent is null ? nameof(SidebarRow.AccessibleName) : nameof(RecentProject.ShelfAccessibleName)), Mode = BindingMode.OneWay });
                AutomationProperties.SetAutomationId(container, row.Kind == SidebarKind.Home ? "voxclip.explorer.home" : "");
                AutomationProperties.SetAccessibilityView(container, row.Kind == SidebarKind.Separator ? AccessibilityView.Raw : AccessibilityView.Content);
                AutomationProperties.SetHeadingLevel(container, IsHeading(row) ? AutomationHeadingLevel.Level2 : AutomationHeadingLevel.None);
            }
            args.ItemContainer = container;
        };
    }

    public DependencyObject? ContainerFromMenuItem(object item) => ContainerFromItem(item);
    public object? MenuItemFromContainer(DependencyObject container) => ItemFromContainer(container);
    protected override void OnKeyDown(KeyRoutedEventArgs args)
    {
        if (args.Key == VirtualKey.Escape && CloseRepair is not null && !InputState.IsTextFocus(FocusManager.GetFocusedElement(XamlRoot)))
        {
            CloseRepair(); args.Handled = true; return;
        }
        if (args.Key is VirtualKey.Up or VirtualKey.Down && !InputState.IsTextFocus(FocusManager.GetFocusedElement(XamlRoot))
            && !InputState.Down(VirtualKey.Control) && !InputState.Down(VirtualKey.Menu) && !InputState.Down(VirtualKey.Shift))
        {
            var current = SelectedIndex;
            var focused = FocusManager.GetFocusedElement(XamlRoot) as DependencyObject;
            for (var index = 0; index < Items.Count; index++)
                if (ContainerFromIndex(index) is DependencyObject container && InputState.DescendsFrom(focused, container)) { current = index; break; }
            var step = args.Key == VirtualKey.Down ? 1 : -1;
            var controls = Footer is DependencyObject footer ? Stops(footer).ToArray() : [];
            var position = Array.FindIndex(controls, control => InputState.DescendsFrom(focused, control));
            if (position >= 0)
            {
                if (position + step >= 0 && position + step < controls.Length) { FocusStop(controls[position + step]); args.Handled = true; return; }
                if (step > 0) { args.Handled = true; return; }
                current = Items.Count;
            }
            for (var index = current + step; index >= 0 && index < Items.Count; index += step)
            {
                if (Items[index] is not SidebarRow { IsEnabled: true } row || !IsDestination(row)) continue;
                ScrollIntoView(row);
                DispatcherQueue.TryEnqueue(() => (ContainerFromItem(row) as Control)?.Focus(FocusState.Keyboard));
                args.Handled = true;
                return;
            }
            if (step > 0 && controls.Length > 0) FocusStop(controls[0]);
            args.Handled = true;
            return;
        }
        base.OnKeyDown(args);
    }
    private static void FocusStop(Control control) { control.StartBringIntoView(); control.Focus(FocusState.Keyboard); }
    private static IEnumerable<Control> Stops(DependencyObject root)
    {
        if (root is UIElement { Visibility: Visibility.Collapsed } or Control { IsEnabled: false }) yield break;
        if (root is Control { IsTabStop: true } control) { yield return control; yield break; }
        for (var index = 0; index < VisualTreeHelper.GetChildrenCount(root); index++)
            foreach (var child in Stops(VisualTreeHelper.GetChild(root, index))) yield return child;
    }
    private static bool IsDestination(SidebarRow row) => row.Kind is SidebarKind.Home or SidebarKind.FullTake or SidebarKind.Clip or SidebarKind.Suggestion or SidebarKind.RecentHeader or SidebarKind.Recent or SidebarKind.Action or SidebarKind.Outline or SidebarKind.ActivityHeader or SidebarKind.ActivityRow;
    private static bool IsHeading(SidebarRow row) => row.Kind is SidebarKind.Project or SidebarKind.SuggestedHeader or SidebarKind.RecentHeader or SidebarKind.ClipsHeader or SidebarKind.OutlineHeader or SidebarKind.ActivityHeader;
}

internal sealed class RecentDisclosure(SidebarRow row, Action<bool> set) : ListViewItem
{
    protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this, row, set);
    protected override void OnKeyDown(KeyRoutedEventArgs args)
    {
        if (args.Key is VirtualKey.Left or VirtualKey.Right or VirtualKey.Enter or VirtualKey.Space && !InputState.Down(VirtualKey.Control) && !InputState.Down(VirtualKey.Menu) && !InputState.Down(VirtualKey.Shift))
        {
            args.Handled = true;
            var value = args.Key is VirtualKey.Enter or VirtualKey.Space ? !row.IsExpanded : args.Key == VirtualKey.Right;
            if (value != row.IsExpanded) set(value);
            return;
        }
        base.OnKeyDown(args);
    }
    private sealed class Peer(RecentDisclosure owner, SidebarRow item, Action<bool> change) : FrameworkElementAutomationPeer(owner), IExpandCollapseProvider
    {
        protected override object GetPatternCore(PatternInterface pattern) => pattern == PatternInterface.ExpandCollapse ? this : base.GetPatternCore(pattern);
        public ExpandCollapseState ExpandCollapseState => item.IsExpanded ? ExpandCollapseState.Expanded : ExpandCollapseState.Collapsed;
        public void Collapse() { if (item.IsExpanded) change(false); }
        public void Expand() { if (!item.IsExpanded) change(true); }
    }
}

internal sealed class ShelfDisclosureButton(bool expanded, Action toggle) : Button
{
    protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this, expanded, toggle);
    protected override void OnKeyDown(KeyRoutedEventArgs args)
    {
        if (args.Key is VirtualKey.Left or VirtualKey.Right && !InputState.Down(VirtualKey.Control) && !InputState.Down(VirtualKey.Menu) && !InputState.Down(VirtualKey.Shift))
        {
            if (expanded != (args.Key == VirtualKey.Right)) toggle();
            args.Handled = true; return;
        }
        base.OnKeyDown(args);
    }
    private sealed class Peer(Button owner, bool open, Action change) : ButtonAutomationPeer(owner), IExpandCollapseProvider
    {
        protected override object GetPatternCore(PatternInterface pattern) => pattern == PatternInterface.ExpandCollapse ? this : base.GetPatternCore(pattern);
        public ExpandCollapseState ExpandCollapseState => open ? ExpandCollapseState.Expanded : ExpandCollapseState.Collapsed;
        public void Collapse() { if (open) change(); }
        public void Expand() { if (!open) change(); }
    }
}
