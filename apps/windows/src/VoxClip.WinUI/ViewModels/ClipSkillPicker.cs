using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.Settings;

namespace VoxClip.App.ViewModels;

internal sealed class ClipSkillPicker
{
    internal enum Use { ClaudeMode, MakeItPostable }

    private readonly string key;
    private readonly string run;
    private string? selected;
    private readonly SkillLibrary library;
    private readonly Action<string, string> save;
    private readonly string[] names;

    internal ClipSkillPicker(Use use, SkillLibrary library, ClipsAutopilotSettings settings, Action<string, string> save)
    {
        (key, run, selected) = use == Use.ClaudeMode
            ? (ClipsMode.ClaudeSkillKey, SkillLibrary.ClaudeMode, settings.ClaudeSkill)
            : (ClipsMode.PostSkillKey, SkillLibrary.MakeItPostable, settings.PostSkill);
        this.library = library;
        this.save = save;
        names = library.CreatorChoices(run).Select(skill => skill.Name).Prepend("").ToArray();
        Options = names.Select(name => name.Length == 0 ? "Default" : name).ToArray();
    }

    internal IReadOnlyList<string> Options { get; }
    internal string? Notice => library.Bind(run, selected)?.Notice;
    internal int SelectedIndex
    {
        get => Math.Max(0, Array.IndexOf(names, selected));
        set
        {
            if (value < 0 || value >= names.Length) return;
            var name = names[value];
            selected = name.Length == 0 ? null : name;
            save(key, name);
        }
    }
}
