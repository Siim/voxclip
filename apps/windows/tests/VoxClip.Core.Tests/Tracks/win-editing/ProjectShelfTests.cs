using System.Text.Json;
using VoxClip.Core.Domain.Shared;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

/// <summary>The Projects panel's Library view (design.md §3.4): each section lists a project once and only the open project leaves Recent, its second line, its title and
/// its middle truncation, replayed from the vectors the Mac Core reads too (shared/fixtures/project-groups/shelf-cases.json).</summary>
public sealed class ProjectShelfTests
{
    private static JsonElement Vectors(string name, params string[] suites)
    {
        using var document = FixtureLoader.ReadJson(Path.Combine("fixtures", "project-groups", name + "-cases.json"));
        var root = document.RootElement.Clone();
        Assert.Equal($"voxclip-project-{name}-cases/1", root.GetProperty("schema").GetString());
        foreach (var suite in suites)
        {
            var names = root.GetProperty(suite).EnumerateArray().Select(row => row.GetProperty("name").GetString()!).ToArray();
            Assert.NotEmpty(names);
            Assert.Distinct(names);
        }
        return root;
    }

    private static void Compare(JsonElement expected, object actual, JsonElement row) =>
        Assert.True(JsonElement.DeepEquals(expected, JsonSerializer.SerializeToElement(actual)), $"{row}: {JsonSerializer.Serialize(actual)}");

    [Fact]
    public void FilterVectors()
    {
        var root = Vectors("filter", "queries", "sessions");
        var files = root.GetProperty("files");
        var groups = root.GetProperty("groups").EnumerateArray().ToArray();
        var order = root.GetProperty("recent").EnumerateArray().Concat(groups.Concat(root.GetProperty("history").EnumerateArray())
            .SelectMany(group => group.GetProperty("members").EnumerateArray())).Select(key => key.GetString()!).ToArray();
        var entries = order.Select(key => files.GetProperty(key)).Select(file => new ShelfCandidate(file.GetProperty("id").GetString(),
            file.GetProperty("path").GetString(), file.GetProperty("title").GetString())).ToArray();
        var manual = groups.Select(group => new ShelfMembership(group.GetProperty("id").GetString()!, group.GetProperty("name").GetString()!,
            group.GetProperty("members").EnumerateArray().Select(key => files.GetProperty(key.GetString()!).GetProperty("id").GetString()!).ToArray())).ToArray();
        foreach (var row in root.GetProperty("queries").EnumerateArray())
        {
            var results = ShelfSearch.Match(row.GetProperty("query").GetString()!, entries, manual);
            var expected = row.GetProperty("expect").EnumerateArray().Select(key => root.GetProperty("hits").GetProperty(key.GetString()!));
            Compare(JsonSerializer.SerializeToElement(expected), results.Select(hit => new { file = order[hit.Index], groups = hit.Groups, secondary = hit.Secondary }), row);
        }
        foreach (var row in root.GetProperty("sessions").EnumerateArray())
        {
            var session = new ShelfFilterSession<JsonElement>();
            session.Update(row.GetProperty("enter").GetString()!, root.GetProperty("state"));
            session.Update(row.GetProperty("then").GetString()!, row.GetProperty("focus"));
            var exit = row.GetProperty("exit").GetString()!;
            Compare(root.GetProperty("state"), session.Update(exit is "clear" or "escape" ? "" : exit, default), row);
            Assert.Empty(session.Query);
        }
    }

    [Fact]
    public void RecoveryVectors()
    {
        var root = Vectors("recovery", "probes", "parents", "locate", "remove", "union");
        var probes = new Dictionary<string, ShelfDiagnosis>();
        foreach (var row in root.GetProperty("probes").EnumerateArray())
        {
            var input = row.GetProperty("probe");
            var result = ShelfDiagnosis.Classify(input[0].GetString(), input[1].GetString(), input[2].GetString());
            probes.Add(row.GetProperty("name").GetString()!, result);
            Compare(row.GetProperty("expect"), new object?[] { result.State, result.Cause, result.Warning, result.Action, result.Action == "repair", result.Action == "open" }, row);
        }
        foreach (var row in root.GetProperty("union").EnumerateArray())
            Assert.Equal(row.GetProperty("expect").GetString(), ShelfDiagnosis.Library(row.GetProperty("sources").EnumerateArray()
                .SelectMany(list => list.EnumerateArray()).Select(key => probes[key.GetString()!])));
        foreach (var row in root.GetProperty("parents").EnumerateArray())
        {
            var reachable = row.GetProperty("reachable").Deserialize<string[]>()!;
            var result = ShelfRecovery.Parent(row.GetProperty("path").GetString(), row.GetProperty("root").GetString(), path => reachable.Contains(path));
            Assert.Equal(row.GetProperty("expect").GetString(), result.Path);
            Assert.Equal(row.GetProperty("reason").GetString(), result.Reason);
            // What a read that found no file means there.
            if (row.TryGetProperty("read", out var read)) Assert.Equal(read.GetString(), ShelfRecovery.NotFound(result.Path));
        }
        var refs = root.GetProperty("refs").EnumerateObject().ToDictionary(pair => pair.Name, pair => new ShelfReference(pair.Value[0].GetString()!, pair.Value[1].GetString()));
        List<ShelfReference> Resolve(JsonElement list) => list.EnumerateArray().Select(key => refs[key.GetString()!]).ToList();
        Dictionary<string, List<ShelfReference>> Store(string key) => root.GetProperty("stores").GetProperty(key).EnumerateObject().ToDictionary(pair => pair.Name, pair => Resolve(pair.Value));
        foreach (var row in root.GetProperty("locate").EnumerateArray())
        {
            var current = Store("base");
            var candidate = row.GetProperty("candidate");
            var error = ShelfRecovery.Locate(current, row.GetProperty("from").GetString()!, refs[row.GetProperty("target").GetString()!],
                candidate.ValueKind == JsonValueKind.Null ? null : candidate[0].GetString(), candidate.ValueKind == JsonValueKind.Null ? null : candidate[2].GetString());
            Assert.Equal(row.GetProperty("error").GetString(), error);
            Compare(JsonSerializer.SerializeToElement(Store(row.GetProperty("expect").GetString()!)), current, row);
        }
        foreach (var row in root.GetProperty("remove").EnumerateArray())
        {
            var current = Store("base");
            var undo = ShelfRecovery.Remove(current, row.GetProperty("from").GetString()!, refs[row.GetProperty("target").GetString()!], "Small Hours", "Field recordings")!;
            Assert.Equal(row.GetProperty("label").GetString(), undo.Label);
            Assert.Equal(row.GetProperty("notice").GetString(), undo.Notice);
            Compare(JsonSerializer.SerializeToElement(row.GetProperty("remaining").EnumerateArray().Select(Resolve)), new[] { "recent", "imports", "g1", "g2" }.Select(key => current[key]), row);
            undo.Restore(current);
            Compare(JsonSerializer.SerializeToElement(Store(row.GetProperty("undo").GetString()!)), current, row);
        }
    }

    [Fact]
    public void MemberClickUndoAndDateVectors()
    {
        var root = Vectors("recovery", "members", "clicks", "undos", "dates");
        var refs = root.GetProperty("refs").EnumerateObject().ToDictionary(pair => pair.Name, pair => new ShelfReference(pair.Value[0].GetString()!, pair.Value[1].GetString()));
        List<ShelfReference> Resolve(JsonElement list) => list.EnumerateArray().Select(key => refs[key.GetString()!]).ToList();
        Dictionary<string, List<ShelfReference>> Stores(JsonElement item) => item.EnumerateObject().ToDictionary(pair => pair.Name, pair => Resolve(pair.Value));
        foreach (var row in root.GetProperty("members").EnumerateArray())
            Assert.True(row.GetProperty("expect").GetString() == ShelfRecovery.VerifiedPath(refs[row.GetProperty("member").GetString()!],
                row.GetProperty("read")[0].GetString()!, row.GetProperty("read")[1].GetString(), Resolve(row.GetProperty("verified"))), row.ToString());
        foreach (var row in root.GetProperty("clicks").EnumerateArray())
            Assert.True(row.GetProperty("expect").GetString() == ShelfRecovery.Opening(row.GetProperty("read")[0].GetString()!, row.GetProperty("read")[1].GetString(),
                row.GetProperty("expected").GetString(), row.GetProperty("member").GetBoolean()), row.ToString());
        foreach (var row in root.GetProperty("undos").EnumerateArray())
        {
            var current = Stores(row.GetProperty("current"));
            var expected = row.GetProperty("expect");
            var undone = ShelfRecovery.Undo(current, Stores(row.GetProperty("before")), Stores(row.GetProperty("after")));
            Assert.True(undone == (expected.ValueKind != JsonValueKind.Null), row.ToString());
            Compare(JsonSerializer.SerializeToElement(Stores(undone ? expected : row.GetProperty("current"))), current, row);
        }
        foreach (var row in root.GetProperty("dates").EnumerateArray())
        {
            var opened = RecentOpenHistory.Parse(row.GetProperty("opened"));
            var dates = RecentOpenHistory.Parse(row.GetProperty("opened"));
            string[] before = row.GetProperty("before").Deserialize<string[]>()!, after = row.GetProperty("after").Deserialize<string[]>()!;
            dates.Follow(before, after);
            Assert.True(RecentOpenHistory.Parse(row.GetProperty("expect")).Entries.OrderBy(pair => pair.Key).SequenceEqual(dates.Entries.OrderBy(pair => pair.Key)), row.ToString());
            dates.Restore(opened, before.Concat(after));
            Assert.True(opened.Entries.OrderBy(pair => pair.Key).SequenceEqual(dates.Entries.OrderBy(pair => pair.Key)), row.ToString());
        }
    }

    [Fact]
    public void SplitterVectors()
    {
        const string key = "ui.layout.explorerWidth";
        foreach (var row in Vectors("splitter-rail", "cases").GetProperty("cases").EnumerateArray())
        {
            var saved = row.GetProperty("settings").Deserialize<Dictionary<string, double?>>()!;
            var layout = new ShelfDock();
            foreach (var step in row.GetProperty("steps").EnumerateArray())
            {
                var command = step.EnumerateObject().Single(item => item.Name != "expect");
                if (command.Name is "load" or "reload") layout = new ShelfDock(saved.GetValueOrDefault(key));
                if (command.Name == "drag") saved[key] = layout.Commit(command.Value.GetDouble());
                layout.Measure(command.Name == "drag" ? null : command.Value.GetDouble(), row.GetProperty("surface").GetString() == "home");
                Compare(step.GetProperty("expect"), new object[] { layout.Width, layout.Rail, layout.AutoClose, layout.Occupied, layout.Enabled }, step);
            }
            Compare(row.GetProperty("saved"), saved, row);
        }
    }
    private static JsonDocument Cases() => FixtureLoader.ReadJson(Path.Combine("fixtures", "project-groups", "shelf-cases.json"));

    private static string? Text(JsonElement item, string name) => item.GetProperty(name).ValueKind == JsonValueKind.Null ? null : item.GetProperty(name).GetString();

    private static ShelfReference Reference(JsonElement item) => new(item.GetProperty("id").GetString()!, Text(item, "path"));

    private static ShelfGroupInput[] Groups(JsonElement list) => list.EnumerateArray().Select(group => new ShelfGroupInput(
        group.GetProperty("id").GetString()!, group.GetProperty("name").GetString()!,
        group.GetProperty("members").EnumerateArray().Select(Reference).ToArray(), group.GetProperty("expanded").GetBoolean())).ToArray();

    private static string Sections(IEnumerable<ShelfSection> sections) => string.Join(" | ", sections.Select(section =>
        $"{section.Id} {section.Count} [{string.Join(",", section.Rows.Select(row => row.Id))}]"));

    private static string Sections(JsonElement expected) => string.Join(" | ", expected.EnumerateArray().Select(section =>
        $"{section.GetProperty("id").GetString()} {section.GetProperty("count").GetInt32()} [{string.Join(",", section.GetProperty("rows").EnumerateArray().Select(row => row.GetString()))}]"));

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
    public void OnlyTheOpenProjectLeavesRecent()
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
            Assert.True(string.Join(",", projection.Recent.Select(row => row.Path ?? row.Id)) == string.Join(",", expect.GetProperty("recent").EnumerateArray().Select(row => row.GetString())), name);
            Assert.True(Sections(projection.Groups) == Sections(expect.GetProperty("groups")), $"{name}: {Sections(projection.Groups)}");
            Assert.True(projection.HistoryCount == expect.GetProperty("historyCount").GetInt32(), name);
            Assert.True(Sections(projection.History) == Sections(expect.GetProperty("history")), $"{name}: {Sections(projection.History)}");
            Assert.True(projection.HistoryExpanded == item.GetProperty("historyExpanded").GetBoolean(), name);
        }
    }
}
