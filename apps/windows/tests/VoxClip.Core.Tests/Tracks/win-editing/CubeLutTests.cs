using System.Numerics;
using System.Text.Json;
using VoxClip.Core.Domain.Clips;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

public sealed class CubeLutTests
{
    [Fact]
    public void RejectsAnOversizedRowWithoutAllocatingItsTokens()
    {
        var directory = Directory.CreateTempSubdirectory("voxclip-malformed-lut-");
        try
        {
            var file = Path.Combine(directory.FullName, "malformed.cube");
            File.WriteAllText(file, "LUT_1D_SIZE 2\r\n0 0 0\r" + string.Concat(Enumerable.Repeat("0 ", 2_000_000)) + new string('\n', 12_000_000));
            var fromDisk = File.ReadAllText(file);
            var before = GC.GetAllocatedBytesForCurrentThread();
            var error = Assert.Throws<CubeLut.ParseException>(() => CubeLut.Parse(fromDisk));
            var allocated = GC.GetAllocatedBytesForCurrentThread() - before;
            Assert.Equal(3, error.Line);
            Assert.InRange(allocated, 0, 64 * 1024);
        }
        finally { directory.Delete(true); }
    }

    private sealed record Sample(string Name, string Text, float[] Input, float Amount, float[] Output);
    private sealed record Invalid(string Text, int Line);
    private sealed record Imported(string Text, string Id, string Label);
    private sealed record Cases(Sample[] Samples, Invalid[] Errors, Imported Imported);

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

    [Fact]
    public void ImportsByContentAndLoadsAfterTheOriginalIsGone()
    {
        var row = ReadCases().Imported;
        var directory = Directory.CreateTempSubdirectory();
        try
        {
            var original = Path.Combine(directory.FullName, "original.cube");
            File.WriteAllText(original, row.Text);
            var library = new ImportedLutLibrary(directory.FullName);
            library.ImportFile(original);
            library.SetDLogMDefault(row.Id);
            File.Delete(original);

            var reopened = new ImportedLutLibrary(directory.FullName);
            Assert.Equal(new ImportedLutLibrary.Entry(row.Id, row.Label), Assert.Single(reopened.Entries()));
            Assert.Equal(row.Label, reopened.Load(row.Id).Title);
            Assert.Equal(row.Id, reopened.DLogMDefault);
            Assert.False(new ClipColorGrade { Preset = row.Id }.IsNeutral);
        }
        finally { directory.Delete(recursive: true); }
    }
}
