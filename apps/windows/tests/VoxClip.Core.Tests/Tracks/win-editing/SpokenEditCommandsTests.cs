using System.Text.Json;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

public sealed class SpokenEditCommandsTests
{
    private sealed record Word(string Id, string Text, double? Start);
    private sealed record Vector(string Name, Word[] Words, string[]? AlreadyCut, int CommandCount, string[] CutWordIds);

    private static readonly IReadOnlyDictionary<string, Vector> Vectors = JsonSerializer
        .Deserialize<Vector[]>(FixtureLoader.ReadText("fixtures/spoken-commands/vectors.json"), new JsonSerializerOptions(JsonSerializerDefaults.Web))!
        .ToDictionary(vector => vector.Name, StringComparer.Ordinal);

    public static TheoryData<string> VectorNames => new(Vectors.Keys);

    [Theory]
    [MemberData(nameof(VectorNames))]
    public void ReplaysSharedVector(string name)
    {
        var vector = Vectors[name];
        var words = vector.Words.Select((word, index) => Timed(word.Id, word.Text, word.Start ?? index)).ToArray();
        var proposal = SpokenEditCommands.Propose(words, vector.AlreadyCut?.ToHashSet(StringComparer.Ordinal));

        Assert.Equal(vector.CommandCount, proposal.CommandCount);
        Assert.Equal(vector.CutWordIds.Order(StringComparer.Ordinal), proposal.CutWordIds.Order(StringComparer.Ordinal));
    }

    [Fact]
    public void ACommandMustOccupyWholeSourceWords()
    {
        var proposal = SpokenEditCommands.Propose(Words("intro-cut", "this.", "cut", "this-extra.", "[cut-this]."));

        Assert.Equal(1, proposal.CommandCount);
        Assert.Equal("4", Assert.Single(proposal.CutWordIds));
    }

    [Fact]
    public void SkipsNonSpeechItemsAndIncludesPunctuationWordsInsideACommand()
    {
        TimedWord[] words =
        [
            Timed("lead:cut", "Cut", 0), Timed("event", "(noise)", 0.4, WordKind.Event),
            Timed("ellipsis", "…", 0.8, WordKind.UnlabeledSpeech), Timed("punct", "—", 1), Timed("tail:this", "this!", 2),
        ];
        var proposal = SpokenEditCommands.Propose(words);

        Assert.Equal(1, proposal.CommandCount);
        Assert.Equal(["lead:cut", "punct", "tail:this"], proposal.CutWordIds.Order(StringComparer.Ordinal));
    }

    [Theory]
    [InlineData("LÕIKA; SEE; VA\u0308LJA", 1)]
    [InlineData("CUT THIS²", 0)]
    [InlineData("ⒶCUT THIS", 0)]
    [InlineData("\u0345-CUT THIS", 0)]
    [InlineData("CUT THİS", 0)]
    public void NormalizesCaseAndCanonicalTextWithoutDroppingLettersOrNumbers(string text, int commandCount)
    {
        var proposal = SpokenEditCommands.Propose(Words(text));

        Assert.Equal(commandCount, proposal.CommandCount);
        Assert.Equal(commandCount, proposal.CutWordIds.Count);
    }

    [Theory]
    [InlineData("Copper", "𐐀")]
    [InlineData("Paint", "We")]
    [InlineData("Cargo", "12")]
    public void SingleGraphemesFunctionWordsAndNumbersDoNotProvideASecondContentWord(string content, string notContent)
    {
        var proposal = SpokenEditCommands.Propose(Words(content, notContent + ".", "Cut", "this.", content, notContent + "."));

        Assert.Equal(1, proposal.CommandCount);
        Assert.Equal(["2", "3"], proposal.CutWordIds.Order(StringComparer.Ordinal));
    }

    private static TimedWord[] Words(params string[] texts) => texts
        .Select((text, index) => Timed(index.ToString(System.Globalization.CultureInfo.InvariantCulture), text, index)).ToArray();

    private static TimedWord Timed(string id, string text, double start, WordKind kind = WordKind.Word) =>
        new(id, text, kind, start, start + 1, null, null, null, null, TimingSource.Native);
}
