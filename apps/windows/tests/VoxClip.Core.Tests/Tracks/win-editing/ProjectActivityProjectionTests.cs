using System.Text.Json;
using VoxClip.Core.Domain.Shared;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

public sealed class ProjectActivityProjectionTests
{
    private sealed record State(string Id, int Decisions, int? Opened, int Modified, string? Export, string? Transcription, string? Working)
    {
        private static ProjectJobState Job(string? state) => state is null ? ProjectJobState.None : Enum.Parse<ProjectJobState>(state, true);

        internal ProjectSummary Summary() => new(Id, Id, 10, 20, 0, Decisions, DateTimeOffset.FromUnixTimeSeconds(Modified),
            Job(Export), Job(Transcription), false, Opened is int seconds ? DateTimeOffset.FromUnixTimeSeconds(seconds) : null);
    }

    private sealed record Vector(string Name, string? Open, string[] Recent, string[][]? Groups, string[]? History,
        Dictionary<string, string>? Files, State[]? Cache, State? Live, string[][] Expect);

    [Fact]
    public void Dispatch()
    {
        using var data = FixtureLoader.ReadJson(Path.Combine("fixtures", "project-groups", "activity-cases.json"));
        static ShelfReference Reference(string id) => new(id, id + ".voxclip");
        static ShelfGroupInput Group(string[] ids) => new(string.Concat(ids), "", ids.Select(Reference).ToArray(), false);
        foreach (var vector in data.RootElement.Deserialize<Vector[]>(JsonSerializerOptions.Web)!)
        {
            var shelf = new ShelfInput(vector.Open is null ? null : Reference(vector.Open), vector.Recent.Select(Reference).ToArray(), 1,
                (vector.Groups ?? []).Select(Group).ToArray(), [Group(vector.History ?? [])], false);
            var files = vector.Files?.ToDictionary(pair => pair.Key, pair => Enum.Parse<ShelfFileState>(pair.Value, true));
            var live = vector.Live is { } state ? new ProjectActivityLive(state.Summary(), state.Working == "transcription",
                state.Working == "export", state.Working == "claude") : null;
            var sections = ProjectActivityProjection.Project(shelf, (vector.Cache ?? []).Select(item => item.Summary()), live, files);
            var actual = sections.Select(section => section.Rows.Select(row => row.Id)
                .Prepend(JsonNamingPolicy.CamelCase.ConvertName(section.Kind.ToString())).ToArray()).ToArray();
            Assert.Equal(vector.Expect, actual);
        }
    }
}
