using VoxClip.App.Services;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Project;

namespace VoxClip.App.ViewModels;

internal sealed class ExportDialogRouting
{
    internal static IReadOnlyList<ExportAspect> PendingAspects { get; } = [ExportAspect.Landscape, ExportAspect.Portrait];

    internal static IEnumerable<ExportDialogRouting> ForAspects(EditorViewModel model, IReadOnlyList<ExportAspect> aspects,
        string? selectedClip, int scopeIndex, int qualityIndex, bool srt, string folder, string pattern) =>
        aspects.Select(shape =>
        {
            var route = new ExportDialogRouting(model, selectedClip, scopeIndex, EditorLayout.Frames.ToList().IndexOf(shape),
                qualityIndex, srt, folder, pattern);
            if (aspects.Count > 1)
            {
                route.Project = ForBatchAspect(route.Project, shape);
                route.usesBatchAspect = true;
            }
            return route;
        });

    internal static Project ForBatchAspect(Project project, ExportAspect aspect) => project with
    {
        Export = project.Export with { Aspect = aspect },
        ClipControls = project.ClipControls.Select(controls => controls with { Shape = null })
            .Where(controls => !controls.IsDefault).ToArray()
    };

    internal Task RecordAsync(ExportLedger ledger, ExportTarget target, string output, CancellationToken ct, VoiceLabLabelPosition? labelPosition = null) =>
        ledger.RecordAsync(Project, target, output, ct, labelPosition, usesBatchAspect);

    internal static IReadOnlyList<ExportScopeKind> Scopes(string? selectedClip) => selectedClip is null
        ? [ExportScopeKind.AllClips, ExportScopeKind.FullVideo] : [ExportScopeKind.ThisClip, ExportScopeKind.AllClips, ExportScopeKind.FullVideo];
    internal static IReadOnlyList<ExportTarget> SelectedTargets(EditorViewModel model, string? selectedClip, int scopeIndex)
        => ExportSelection.Targets(Scopes(selectedClip)[scopeIndex], selectedClip, model.KeptClips.Select(clip => clip.Id).ToArray());
    internal Project Project { get; private set; }
    internal IReadOnlyList<ExportTarget> Targets { get; }
    private bool usesBatchAspect;
    private readonly EditState? state;
    private readonly IReadOnlyDictionary<string, string> titles;
    private readonly string pattern;

    internal ExportDialogRouting(EditorViewModel model, string? selectedClip, int scopeIndex, int aspectIndex, int qualityIndex,
        bool srt, string folder, string pattern)
    {
        if (!Path.IsPathFullyQualified(folder)) throw new ArgumentException("Choose an absolute destination folder.", nameof(folder));
        if (qualityIndex is < 0 or > 1) throw new ArgumentOutOfRangeException(nameof(qualityIndex));
        Project = model.Project with { Export = new(EditorLayout.Frames[aspectIndex], (ExportQuality)qualityIndex, srt, folder) };
        Targets = SelectedTargets(model, selectedClip, scopeIndex);
        state = model.State;
        titles = model.Clips.ToDictionary(clip => clip.Id, clip => clip.Title, StringComparer.Ordinal);
        this.pattern = pattern;
    }
    internal EditState? State(ExportTarget target) => ExportSelection.Scope(state, target);
    internal (string Mp4, string? Srt) Paths(ExportTarget target) => ExportSelection.Paths(Project.Title ?? "Untitled take",
        target is ExportTarget.Clip clip ? titles[clip.Id] : null, Project.Export.Aspect, Project.Export.Srt, Project.Export.Folder!, pattern);
    internal async Task<ExportJob> JobAsync(ExportTarget target, Func<Project, EditState?, CancellationToken, Task<ComposeSnapshot>> snapshot, CancellationToken ct)
    {
        if (!Targets.Contains(target)) throw new ArgumentException("Choose a routed target.", nameof(target));
        var scoped = State(target);
        var project = ExportRenderInput.ScopedProject(Project, scoped);
        var compose = await snapshot(project, scoped, ct);
        var paths = Paths(target);
        return new(compose, target, Project.Export.Aspect, Project.Export.Quality, paths.Mp4, paths.Srt);
    }

    internal async Task<IDisposable> OpenSourcesAsync(ComposeSnapshot snapshot, IProjectStore store, CancellationToken ct)
    {
        var primary = Project.Media.Source;
        var multipleRecordings = snapshot.SpanSources.Count > 0;
        IEnumerable<(string ContentKey, string Label, string Path)> sources = !multipleRecordings
            ? [(primary.ContentKey, ProjectClock.Label(primary), snapshot.Media.Path)]
            : snapshot.SpanSources.Select(source => (source.ContentKey, source.Label, source.Path)).Distinct();
        var reads = new SourceReads();
        try
        {
            foreach (var (key, label, path) in sources)
            {
                try { reads.Files.Add(new(path, FileMode.Open, FileAccess.Read, FileShare.Read)); }
                catch (IOException) when (multipleRecordings && !File.Exists(path))
                { throw new InvalidOperationException($"{label} is missing. Locate it to use its words."); }
                if (await store.ComputeContentKeyAsync(path, null, ct) != key)
                    throw new InvalidOperationException(multipleRecordings ? $"{label} changed on disk. Locate the original to use its words."
                        : "This video changed. Find the original video before exporting. Your edits are saved.");
            }
            return reads;
        }
        catch
        {
            reads.Dispose();
            throw;
        }
    }

    private sealed class SourceReads : IDisposable
    {
        internal List<FileStream> Files { get; } = [];
        public void Dispose() { foreach (var file in Files) file.Dispose(); }
    }
}
