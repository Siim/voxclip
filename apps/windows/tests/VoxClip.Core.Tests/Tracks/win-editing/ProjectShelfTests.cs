using System.Text.Json;
using VoxClip.Core.Domain.Shared;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

/// <summary>The Projects panel's Library view (design.md §3.4): one row per project per view, its second line, its title and
/// its middle truncation, replayed from the vectors the Mac Core reads too (shared/fixtures/project-groups/shelf-cases.json).</summary>
public sealed class ProjectShelfTests
{
    private static JsonDocument Cases() => FixtureLoader.ReadJson(Path.Combine("fixtures", "project-groups", "shelf-cases.json"));

    private static string? Text(JsonElement item, string name) => item.GetProperty(name).ValueKind == JsonValueKind.Null ? null : item.GetProperty(name).GetString();

    private static ShelfReference Reference(JsonElement item) => new(item.GetProperty("id").GetString()!, Text(item, "path"));

    private static ShelfGroupInput[] Groups(JsonElement list) => list.EnumerateArray().Select(group => new ShelfGroupInput(
        group.GetProperty("id").GetString()!, group.GetProperty("name").GetString()!,
        group.GetProperty("members").EnumerateArray().Select(Reference).ToArray(), group.GetProperty("expanded").GetBoolean())).ToArray();

    private static string Sections(IEnumerable<ShelfSection> sections) => string.Join(" | ", sections.Select(section =>
        $"{section.Id} {section.Count} [{string.Join(",", section.Rows.Select(row => row.Id))}] {section.ShownElsewhere}"));

    private static string Sections(JsonElement expected) => string.Join(" | ", expected.EnumerateArray().Select(section =>
        $"{section.GetProperty("id").GetString()} {section.GetProperty("count").GetInt32()} [{string.Join(",", section.GetProperty("rows").EnumerateArray().Select(row => row.GetString()))}] {section.GetProperty("shownElsewhere").GetInt32()}"));

    [Fact]
    public void StatusPrecedenceAndWords()
    {
        using var cases = Cases();
        Assert.Equal("voxclip-project-shelf-cases/1", cases.RootElement.GetProperty("schema").GetString());
        Assert.NotEqual(0, cases.RootElement.GetProperty("status").GetArrayLength());
        foreach (var item in cases.RootElement.GetProperty("status").EnumerateArray())
        {
            var name = item.GetProperty("name").GetString();
            var file = Enum.Parse<ShelfFileState>(item.GetProperty("file").GetString()!, ignoreCase: true);
            ShelfJob? job = item.GetProperty("job") is { ValueKind: JsonValueKind.Object } value
                ? new ShelfJob(value.GetProperty("kind").GetString() == "exporting" ? ShelfJobKind.Exporting : ShelfJobKind.Transcribing,
                    value.GetProperty("fraction").ValueKind == JsonValueKind.Null ? null : value.GetProperty("fraction").GetDouble())
                : null;
            var line = ProjectShelf.Status(file, item.GetProperty("needsReview").GetBoolean(), job, item.GetProperty("meta").GetString()!);
            var expect = item.GetProperty("expect");
            Assert.True(line.Kind.ToString().Equals(expect.GetProperty("kind").GetString(), StringComparison.OrdinalIgnoreCase), name);
            Assert.True(line.Text == expect.GetProperty("text").GetString(), $"{name}: {line.Text}");
        }
    }

    [Fact]
    public void MetaJoinsWhatIsKnown()
    {
        using var cases = Cases();
        foreach (var item in cases.RootElement.GetProperty("meta").EnumerateArray())
        {
            int? clips = item.GetProperty("clips").ValueKind == JsonValueKind.Null ? null : item.GetProperty("clips").GetInt32();
            Assert.True(ProjectShelf.Meta(Text(item, "duration"), Text(item, "day"), clips) == item.GetProperty("expect").GetString(), item.GetProperty("name").GetString());
        }
    }

    [Fact]
    public void TitlesFallBackToTheFileName()
    {
        using var cases = Cases();
        foreach (var item in cases.RootElement.GetProperty("titles").EnumerateArray())
            Assert.True(ProjectShelf.Title(Text(item, "saved"), Text(item, "path")) == item.GetProperty("expect").GetString(), item.GetProperty("name").GetString());
    }

    [Fact]
    public void MiddleTruncationKeepsPrefixAndSuffix()
    {
        using var cases = Cases();
        foreach (var item in cases.RootElement.GetProperty("truncate").EnumerateArray())
            Assert.True(ProjectShelf.MiddleTruncated(item.GetProperty("text").GetString()!, item.GetProperty("limit").GetInt32()) == item.GetProperty("expect").GetString(),
                item.GetProperty("name").GetString());
    }

    [Fact]
    public void EachProjectShowsOncePerView()
    {
        using var cases = Cases();
        foreach (var item in cases.RootElement.GetProperty("projections").EnumerateArray())
        {
            var name = item.GetProperty("name").GetString();
            int? limit = item.GetProperty("recentLimit").ValueKind == JsonValueKind.Null ? null : item.GetProperty("recentLimit").GetInt32();
            var projection = ProjectShelf.Project(new ShelfInput(
                item.GetProperty("open") is { ValueKind: JsonValueKind.Object } open ? Reference(open) : null,
                item.GetProperty("recent").EnumerateArray().Select(Reference).ToArray(), limit,
                Groups(item.GetProperty("groups")), Groups(item.GetProperty("history")), item.GetProperty("historyExpanded").GetBoolean()));
            var expect = item.GetProperty("expect");
            Assert.True(string.Join(",", projection.Recent.Select(row => row.Id)) == string.Join(",", expect.GetProperty("recent").EnumerateArray().Select(row => row.GetString())), name);
            Assert.True(Sections(projection.Groups) == Sections(expect.GetProperty("groups")), $"{name}: {Sections(projection.Groups)}");
            Assert.True(projection.HistoryCount == expect.GetProperty("historyCount").GetInt32(), name);
            Assert.True(Sections(projection.History) == Sections(expect.GetProperty("history")), $"{name}: {Sections(projection.History)}");
            Assert.True(projection.HistoryExpanded == item.GetProperty("historyExpanded").GetBoolean(), name);
        }
    }
}
