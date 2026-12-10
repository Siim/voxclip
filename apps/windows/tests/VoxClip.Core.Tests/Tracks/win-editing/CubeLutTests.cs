using System.Numerics;
using System.Text.Json;
using VoxClip.Core.Domain.Clips;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

public sealed class CubeLutTests
{
    private sealed record Sample(string Name, string Text, float[] Input, float Amount, float[] Output);
    private sealed record Invalid(string Text, int Line);
    private sealed record Cases(Sample[] Samples, Invalid[] Errors);

    private static Cases ReadCases() => JsonSerializer.Deserialize<Cases>(
        FixtureLoader.ReadText("fixtures/looks/cube-cases.json"), new JsonSerializerOptions(JsonSerializerDefaults.Web))!;

    [Fact]
    public void SamplesDomainAndMixesTowardIdentity()
    {
        foreach (var sample in ReadCases().Samples)
        {
            var input = new Vector3(sample.Input[0], sample.Input[1], sample.Input[2]);
            var actual = CubeLut.Parse(sample.Text).Apply(input, sample.Amount);
            var expected = new Vector3(sample.Output[0], sample.Output[1], sample.Output[2]);
            Assert.True(Vector3.Distance(actual, expected) < 0.000001f, sample.Name);
        }
    }

    [Fact]
    public void RefusesInvalidTablesAtTheOffendingLine()
    {
        foreach (var invalid in ReadCases().Errors)
            Assert.Equal(invalid.Line, Assert.Throws<CubeLut.ParseException>(() => CubeLut.Parse(invalid.Text)).Line);
    }
}
