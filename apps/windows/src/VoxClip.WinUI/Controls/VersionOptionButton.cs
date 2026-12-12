using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;

namespace VoxClip.App.Controls;

/// <summary>
/// A change-card version pill or row that exposes UI Automation SelectionItem (IsSelected) inside a single-selection
/// container so Narrator announces "selected" on open and after switching (#114 A7). Its container sets the state of every
/// version before raising any event (<see cref="VersionSelection"/>, #114 B4).
/// </summary>
internal sealed class VersionOptionButton : Button
{
    internal string? OptionId { get; init; }
    internal bool Selected { get; private set; }
    internal Action? SelectAction { get; set; }
    internal VersionSelectionPanel? Container { get; set; }

    internal void SetSelected(bool selected) => Selected = selected;

    /// <summary>Raises the events for a state <see cref="SetSelected"/> just changed.</summary>
    internal void RaiseSelectionChanged()
    {
        var selected = Selected;
        if (FrameworkElementAutomationPeer.FromElement(this) is not { } peer) return;
        if (AutomationPeer.ListenerExists(AutomationEvents.PropertyChanged))
            peer.RaisePropertyChangedEvent(SelectionItemPatternIdentifiers.IsSelectedProperty, !selected, selected);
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
        public void AddToSelection() { if (VersionSelection.Add(owner.Selected, owner.Container?.HasSelection == true)) Select(); }
        public void RemoveFromSelection() => VersionSelection.Remove(owner.Selected);
    }
}

/// <summary>Single-selection container for change-card version pills or rows, backing UIA SelectionContainer.</summary>
internal sealed class VersionSelectionPanel : StackPanel
{
    internal bool HasSelection => Children.OfType<VersionOptionButton>().Any(item => item.Selected);

    /// <summary>Selects the version with this ID: every option's state changes first, then the deselected and selected
    /// options raise their events (#114 B4).</summary>
    internal void SelectOption(string? optionId)
    {
        foreach (var option in VersionSelection.Apply(Children.OfType<VersionOptionButton>(), item => item.OptionId == optionId,
                     item => item.Selected, (item, selected) => item.SetSelected(selected)))
            option.RaiseSelectionChanged();
    }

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
