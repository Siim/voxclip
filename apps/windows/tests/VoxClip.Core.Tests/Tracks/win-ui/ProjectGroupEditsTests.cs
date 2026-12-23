#if WIN_UI_TESTS
using System.Text.Json;
using VoxClip.App.ViewModels;
using VoxClip.Core.Services.Settings;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Ui.Tests;

/// <summary>Editing manual groups in the Library view (design.md §3.4, #150 package 2), against the table the Mac tests read too:
/// the header's context menu, name checks, delete and move with an inline Undo, and what a drop does and says.</summary>
public sealed class ProjectGroupEditsTests
{
    private static JsonElement Vector()
    {
        using var fixture = FixtureLoader.ReadJson("fixtures/project-groups/group-edits.json");
        return fixture.RootElement.Clone();
    }

    private static ProjectGroupReference Reference(JsonElement element) =>
        new(element.GetProperty("id").GetString()!, element.TryGetProperty("path", out var path) && path.ValueKind == JsonValueKind.String ? path.GetString() : null);

    private static string? Text(JsonElement element, string name) =>
        element.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;

    [Fact]
    public void TheHeaderMenuAndNamesFollowTheSharedTable()
    {
        var vector = Vector();
        Assert.Equal("voxclip-project-group-edits/1", vector.GetProperty("schema").GetString());
        var groups = ProjectGroups.Decode(vector.GetProperty("groups"));
        foreach (var menu in vector.GetProperty("menus").EnumerateArray())
        {
            var name = menu.GetProperty("name").GetString();
            var items = groups.HeaderMenu(menu.GetProperty("group").GetString()!);
            var expect = menu.GetProperty("expect").EnumerateArray().ToArray();
            Assert.True(expect.Select(item => item.GetProperty("title").GetString()).SequenceEqual(items.Select(item => item.Title)), name);
            Assert.True(expect.Select(item => item.GetProperty("enabled").GetBoolean()).SequenceEqual(items.Select(item => item.Enabled)), name);
            Assert.True(expect.Select(item => Text(item, "reason")).SequenceEqual(items.Select(item => item.Reason)), name);
        }
        foreach (var check in vector.GetProperty("names").EnumerateArray())
            Assert.True(Text(check, "expect") == groups.ValidName(check.GetProperty("input").GetString()!, Text(check, "excluding")), check.GetProperty("name").GetString());
    }

    [Fact]
    public void DuplicateDropKeepsUndoAndRepairRebasesButExternalEditsInvalidateIt()
    {
        var groups = ProjectGroups.Decode(Vector().GetProperty("groups"));
        var before = groups.Encode();
        var text = GroupEdits.Delete(groups, "g2")!;
        var notice = new ShelfNotice(text, before, groups.Encode());
        var drop = GroupEdits.Drop(groups, [new(new("a", "/p/a.voxclip"), "g1", "A")], "g1");
        Assert.False(drop.Changed);
        Assert.Same(notice, notice.Feedback(drop.Notice!));
        Assert.Equal(3, ProjectGroups.Decode(notice.Undo!.Value).Entries.Count);
        Assert.True(notice.AppliesTo(groups));
        static bool Move(ProjectGroups model) => model.RepairMembers(member => member.Id == "a" ? "/new/a.voxclip" : null);
        var repaired = notice.Repair(Move);
        Move(groups);
        Assert.True(repaired.AppliesTo(groups));
        var restored = ProjectGroups.Decode(repaired.Undo!.Value);
        Assert.Equal(["g1", "g2", "g3"], restored.Entries.Select(group => group.Id));
        Assert.Equal("/new/a.voxclip", Assert.Single(restored.Entries[0].Projects).Path);
        groups.Create("Another window");
        Assert.False(repaired.AppliesTo(groups));
        Assert.False(repaired.AppliesTo(restored));
    }

    [Fact]
    public void DeleteAndMoveSayHowToUndo()
    {
        var vector = Vector();
        foreach (var edit in vector.GetProperty("edits").EnumerateArray())
        {
            var name = edit.GetProperty("name").GetString();
            var groups = ProjectGroups.Decode(vector.GetProperty("groups"));
            var before = groups.Encode();
            var id = edit.GetProperty("group").GetString()!;
            var undo = edit.GetProperty("kind").GetString() == "delete" ? GroupEdits.Delete(groups, id) : GroupEdits.Move(groups, id, edit.GetProperty("by").GetInt32());
            Assert.True(edit.GetProperty("undo").GetString() == undo, name);
            Assert.True(edit.GetProperty("order").EnumerateArray().Select(item => item.GetString()).SequenceEqual(groups.Entries.Select(group => group.Id)), name);
            // Every remaining group keeps its projects, and Undo writes the earlier groups back.
            var original = ProjectGroups.Decode(vector.GetProperty("groups"));
            foreach (var group in groups.Entries)
                Assert.True(original.Entries.Single(item => item.Id == group.Id).Projects.SequenceEqual(group.Projects), name);
            Assert.True(original.Entries.Select(group => group.Id).SequenceEqual(ProjectGroups.Decode(before).Entries.Select(group => group.Id)), name);
        }
    }

    [Fact]
    public void DropsFollowTheSharedTable()
    {
        var vector = Vector();
        foreach (var drop in vector.GetProperty("drops").EnumerateArray())
        {
            var name = drop.GetProperty("name").GetString();
            var groups = ProjectGroups.Decode(vector.GetProperty("groups"));
            var project = Reference(drop.GetProperty("project"));
            var title = drop.GetProperty("title").GetString()!;
            var source = Text(drop, "source");
            var target = Text(drop, "target");
            var expect = drop.GetProperty("expect");
            var outcome = groups.DropOutcome(project, title, source, target);
            Assert.True(expect.GetProperty("label").GetString() == outcome.Label, name);
            Assert.True(Text(expect, "glyph") == outcome.Glyph, name);
            Assert.True(expect.GetProperty("changes").GetBoolean() == outcome.Changes, name);
            Assert.True(Text(expect, "notice") == outcome.Notice, name);
            var before = groups.Encode().GetRawText();
            var (changed, notice) = GroupEdits.Drop(groups, [new(project, source, title)], target);
            Assert.True(expect.GetProperty("changes").GetBoolean() == changed, name);
            Assert.True((groups.Encode().GetRawText() != before) == changed, name);
            Assert.True(Text(expect, "notice") == notice, name);
            if (target is null && source is not null)
                Assert.False(groups.Entries.Single(group => group.Id == source).Projects.Any(member => member.Id == project.Id), name);
        }
    }

    [Fact]
    public void DuplicateGroupIdsSurviveAnUnrelatedEditAndTheFooterNeverRepeatsAKey()
    {
        var stored = Vector().GetProperty("collisions");
        var groups = ProjectGroups.Read(new AppSettings("voxclip-settings/1").With(ProjectGroups.Key, stored));
        Assert.NotNull(groups.Create("Other"));
        var saved = ProjectGroups.Decode(groups.Encode());
        Assert.Equal(["g1", "g1-3", "g1-2"], saved.Entries.Take(3).Select(group => group.Id));
        Assert.Equal(["Field recordings", "Copy", "Reserved", "Other"], saved.Entries.Select(group => group.Name));
        Assert.Equal("a", Assert.Single(saved.Entries[0].Projects).Id);
        Assert.Equal("b", Assert.Single(saved.Entries[1].Projects).Id);
        var parts = new ShelfFooterParts<object>();
        var children = new List<object>();
        parts.Sync(children, [("group:g1", "a"), ("group:g1", "b")], _ => new object(), (_, _) => { });
        Assert.Single(children);
    }
}
#endif
