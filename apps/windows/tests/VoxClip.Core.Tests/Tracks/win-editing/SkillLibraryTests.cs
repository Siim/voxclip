using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

public sealed class SkillLibraryTests
{
    [Fact]
    public void ResolvesTheEffectiveLibrary()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/skills/library.json"))!;
        static Dictionary<string, string> Read(JsonNode node) => node.AsObject().ToDictionary(pair => pair.Key, pair => pair.Value!.GetValue<string>());
        var library = new SkillLibrary(Read(vector["shipped"]!), Read(vector["creator"]!));
        var expected = vector["expected"]!.AsArray();
        Assert.Equal(expected.Select(entry => (string?)entry!["name"]), library.Entries.Select(entry => entry.Name));
        foreach (var item in expected)
        {
            var entry = Assert.Single(library.Entries, entry => entry.Name == (string?)item!["name"]);
            Assert.Equal((string?)item!["category"], entry.Category);
            if (item["description"] is { } description) Assert.Equal((string?)description, entry.Description);
            Assert.Equal((string?)item["runs"], entry.Runs);
            Assert.Equal((string?)item["text"], entry.Resolved?.Text);
            Assert.Equal((string?)item["reason"], entry.Reason);
        }
    }
}
