using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;

namespace VoxClip.App.Controls;

/// <summary>
/// A change-card version pill or row that exposes UI Automation SelectionItem (IsSelected) inside a single-selection
/// container so Narrator announces "selected" on open and after switching (#114 A7).
/// </summary>
internal sealed class VersionOptionButton : Button
{
    internal bool Selected { get; private set; }
    internal Action? SelectAction { get; set; }
    internal VersionSelectionPanel? Container { get; set; }

    internal void UpdateSelection(bool selected)
    {
        if (Selected == selected) return;
        var previous = Selected;
        Selected = selected;
        if (FrameworkElementAutomationPeer.FromElement(this) is not { } peer) return;
        if (AutomationPeer.ListenerExists(AutomationEvents.PropertyChanged))
            peer.RaisePropertyChangedEvent(SelectionItemPatternIdentifiers.IsSelectedProperty, previous, selected);
        var change = selected
            ? AutomationEvents.SelectionItemPatternOnElementSelected
            : AutomationEvents.SelectionItemPatternOnElementRemovedFromSelection;
        if (AutomationPeer.ListenerExists(change)) peer.RaiseAutomationEvent(change);
    }

    protected override AutomationPeer OnCreateAutomationPeer() => new OptionPeer(this);

    private sealed class OptionPeer(VersionOptionButton owner) : ButtonAutomationPeer(owner), ISelectionItemProvider
    {
        protected override object GetPatternCore(PatternInterface pattern) =>
            pattern == PatternInterface.SelectionItem ? this : base.GetPatternCore(pattern);
        public bool IsSelected => owner.Selected;
        public IRawElementProviderSimple SelectionContainer => ProviderFromPeer(CreatePeerForElement(owner.Container!));
        public void Select() { if (owner.IsEnabled) owner.SelectAction?.Invoke(); }
        public void AddToSelection() => Select();
        public void RemoveFromSelection() { }
    }
}

/// <summary>Single-selection container for change-card version pills or rows, backing UIA SelectionContainer.</summary>
internal sealed class VersionSelectionPanel : StackPanel
{
    protected override AutomationPeer OnCreateAutomationPeer() => new SelectionPeer(this);

    private sealed class SelectionPeer(VersionSelectionPanel owner) : FrameworkElementAutomationPeer(owner), ISelectionProvider
    {
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Group;
        protected override object GetPatternCore(PatternInterface pattern) =>
            pattern == PatternInterface.Selection ? this : base.GetPatternCore(pattern);
        public bool CanSelectMultiple => false;
        public bool IsSelectionRequired => true;
        public IRawElementProviderSimple[] GetSelection() => owner.Children.OfType<VersionOptionButton>()
            .Where(item => item.Selected)
            .Select(item => ProviderFromPeer(CreatePeerForElement(item))).ToArray();
    }
}
