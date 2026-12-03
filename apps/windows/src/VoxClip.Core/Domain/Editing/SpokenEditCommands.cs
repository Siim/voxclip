using System.Collections.Frozen;
using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;

namespace VoxClip.Core.Domain.Editing;

/// <summary>Detects spoken retake commands and matching restarts (editing §5.1a).</summary>
public static class SpokenEditCommands
{
    /// <summary>The proposed cuts, without changes to the source transcript.</summary>
    public sealed class Proposal
    {
        internal Proposal(int commandCount, IReadOnlySet<string> cutWordIds)
        {
            CommandCount = commandCount;
            CutWordIds = cutWordIds;
        }

        /// <summary>The number of non-overlapping commands recognized.</summary>
        public int CommandCount { get; }
        /// <summary>The source IDs to cut for the commands and any matching attempts.</summary>
        public IReadOnlySet<string> CutWordIds { get; }
    }

    private const double ShortPause = 0.3;

    private static readonly string[][] Phrases =
    [
        ["cut", "this", "again"], ["cut", "this"], ["cut", "that"], ["scratch", "that"],
        ["let", "me", "redo", "that"], ["start", "again"], ["lõika", "see", "välja"], ["uuesti"],
    ];

    private static readonly FrozenSet<string> FunctionWords = """
        about after again all also am an and any are as at back be because been before being but by can could did do does
        doing down each for from get got had has have he her here him his how if in into is it its just let like may me
        might more most much must my no not now of off on one only or other our out over really said same she should so
        some than that the their them then there these they thing things this those through to too up us very was we
        well were what when where which who will with would yeah yes you your
        aga alla ega ei ehk enne et ja juba kas ka kes küll kui kuid ma me meid meil meie mind minu mis mu mul nad nagu
        need nii ning nüüd oli olemas oleks olen olid olla olnud oma on peale pärast praegu saab sa saad said saab seda
        see seal seda selle sest siin siis sina sind sinu sul ta teda teile te teie tema too või väga veel välja ära üle
        """.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).ToFrozenSet(StringComparer.Ordinal);

    /// <summary>Scans source-order words, excluding non-speech and previously cut items.</summary>
    public static Proposal Propose(IReadOnlyList<TimedWord> words, IReadOnlySet<string>? alreadyCut = null)
    {
        var excluded = alreadyCut?.ToHashSet(StringComparer.Ordinal);
        var visible = words.Where(word => word.Kind == WordKind.Word && excluded?.Contains(word.Id) != true).ToArray();
        bool UtteranceBoundary(int index) => index == 0 || index == visible.Length || EndsSentence(visible[index - 1].Text) ||
            visible[index].Start - visible[index - 1].End >= 1;
        var tokensByWord = visible.Select(word => Tokenize(word.Text)).ToArray();
        var tokens = new List<(string Text, int WordIndex, bool First, bool Last)>();
        for (var wordIndex = 0; wordIndex < tokensByWord.Length; wordIndex++)
        {
            var parts = tokensByWord[wordIndex];
            for (var partIndex = 0; partIndex < parts.Length; partIndex++)
                tokens.Add((parts[partIndex], wordIndex, partIndex == 0, partIndex == parts.Length - 1));
        }

        var commands = new List<(int Start, int End)>();
        for (var cursor = 0; cursor < tokens.Count;)
        {
            var start = tokens[cursor].WordIndex;
            var phrase = tokens[cursor].First ? Phrases.FirstOrDefault(phrase => Matches(tokens, cursor, phrase) &&
                !Enumerable.Range(start + 1, tokens[cursor + phrase.Length - 1].WordIndex - start).Any(UtteranceBoundary)) : null;
            if (phrase is null)
            {
                cursor++;
                continue;
            }
            commands.Add((start, tokens[cursor + phrase.Length - 1].WordIndex + 1));
            cursor += phrase.Length;
        }

        var cuts = new HashSet<string>(StringComparer.Ordinal);
        var commandCount = 0;
        var previousEnd = 0;
        for (var commandIndex = 0; commandIndex < commands.Count; commandIndex++)
        {
            var (commandStart, commandEnd) = commands[commandIndex];
            // A sentence end, a dash or a long pause marks the left edge. A short pause counts only when the
            // next sentence repeats the attempt.
            var markedLeft = UtteranceBoundary(commandStart) || EndsSentence(visible[commandStart - 1].Text, orMarkedBreak: true);
            if (!markedLeft && visible[commandStart].Start - visible[commandStart - 1].End < ShortPause) continue;
            var nextStart = commandIndex + 1 < commands.Count ? commands[commandIndex + 1].Start : visible.Length;
            var restartFirst = commandEnd;
            while (restartFirst < nextStart && tokensByWord[restartFirst].Length == 0) restartFirst++;
            var hasRightBoundary = Enumerable.Range(commandEnd, restartFirst - commandEnd + 1).Any(UtteranceBoundary);

            int? matchingAttemptStart = null;
            var attemptLast = commandStart - 1;
            while (attemptLast >= previousEnd && tokensByWord[attemptLast].Length == 0) attemptLast--;
            if (attemptLast >= previousEnd && restartFirst < nextStart)
            {
                var attemptStart = attemptLast;
                while (attemptStart > previousEnd && !EndsSentence(visible[attemptStart - 1].Text)) attemptStart--;
                var restartEnd = restartFirst + 1;
                while (restartEnd < nextStart && !EndsSentence(visible[restartEnd - 1].Text)) restartEnd++;
                var repeated = ContentWords(visible, attemptStart, commandStart);
                repeated.IntersectWith(ContentWords(visible, restartFirst, restartEnd));
                if (repeated.Count >= 2) matchingAttemptStart = attemptStart;
            }

            // A bare "uuesti" also begins ordinary clauses, so it needs a boundary after it as well.
            var bareUuesti = commandEnd - commandStart == 1 && tokensByWord[commandStart] is ["uuesti"];
            if (!markedLeft && matchingAttemptStart is null) continue;
            if (!hasRightBoundary && (matchingAttemptStart is null || bareUuesti)) continue;
            commandCount++;
            previousEnd = commandEnd;
            for (var wordIndex = matchingAttemptStart ?? commandStart; wordIndex < commandEnd; wordIndex++)
                cuts.Add(visible[wordIndex].Id);
        }
        return new Proposal(commandCount, cuts.ToFrozenSet(StringComparer.Ordinal));
    }

    private static bool Matches(List<(string Text, int WordIndex, bool First, bool Last)> tokens, int cursor, string[] phrase)
    {
        var end = cursor + phrase.Length;
        if (end > tokens.Count || !tokens[end - 1].Last) return false;
        for (var partIndex = 0; partIndex < phrase.Length; partIndex++)
            if (tokens[cursor + partIndex].Text != phrase[partIndex]) return false;
        return true;
    }

    private static string[] Tokenize(string text)
    {
        var lower = EditingAlgorithms.WellFormed(text).Replace("\u0130", "i\u0307", StringComparison.Ordinal).ToLowerInvariant();
        var tokens = new List<string>();
        var elements = StringInfo.GetTextElementEnumerator(lower);
        var start = -1;
        while (elements.MoveNext())
        {
            var index = elements.ElementIndex;
            var initial = Rune.GetRuneAt(lower, index);
            if (IsLetter(initial) || Rune.IsNumber(initial))
            {
                if (start < 0) start = index;
            }
            else if (start >= 0)
            {
                tokens.Add(EditingAlgorithms.Nfc(lower[start..index]));
                start = -1;
            }
        }
        if (start >= 0) tokens.Add(EditingAlgorithms.Nfc(lower[start..]));
        return tokens.ToArray();
    }

    private static bool EndsSentence(string text, bool orMarkedBreak = false)
    {
        const string closing = "\"'”’»)]}";
        var last = ReadOnlySpan<char>.Empty;
        var remainder = EditingAlgorithms.WellFormed(text).AsSpan();
        while (!remainder.IsEmpty)
        {
            var length = StringInfo.GetNextTextElementLength(remainder);
            var element = remainder[..length];
            Rune.DecodeFromUtf16(element, out var initial, out _);
            if (!Rune.IsWhiteSpace(initial) && (length != 1 || !closing.Contains(element[0], StringComparison.Ordinal)))
                last = element;
            remainder = remainder[length..];
        }
        return last.Length == 1 && (TranscriptParagraphs.EndsSentence(last.ToString()) || (orMarkedBreak && last[0] == '—'));
    }

    private static HashSet<string> ContentWords(TimedWord[] words, int start, int end)
    {
        var result = new HashSet<string>(StringComparer.Ordinal);
        for (var wordIndex = start; wordIndex < end; wordIndex++)
        {
            var text = words[wordIndex].Text;
            if (text.Contains('\'') || text.Contains('’'))
                text = Regex.Replace(text.ToLowerInvariant(), @"\b[a-z]+n['’]t\b|(?<=\p{L})['’](?:re|ve|ll|[dms])\b", "");
            foreach (var token in Tokenize(text))
                if (!FunctionWords.Contains(token) && IsContentWord(token)) result.Add(token);
        }
        return result;
    }

    private static bool IsContentWord(string token)
    {
        if (StringInfo.GetNextTextElementLength(token) == token.Length) return false;
        var elements = StringInfo.GetTextElementEnumerator(token);
        while (elements.MoveNext())
            if (IsLetter(Rune.GetRuneAt(token, elements.ElementIndex))) return true;
        return false;
    }

    private static bool IsLetter(Rune initial)
    {
        if (Rune.IsLetter(initial) || Rune.GetUnicodeCategory(initial) == UnicodeCategory.LetterNumber) return true;
        var index = OtherAlphabeticRangeBoundaries.BinarySearch(initial.Value);
        return index >= 0 ? (index & 1) == 0 : (~index & 1) != 0;
    }

    /// <summary>Half-open Unicode Alphabetic ranges outside the letter categories, from Swift's scalar properties.</summary>
    private static ReadOnlySpan<int> OtherAlphabeticRangeBoundaries =>
    [
        0x345, 0x346, 0x363, 0x370, 0x5B0, 0x5BE, 0x5BF, 0x5C0,
        0x5C1, 0x5C3, 0x5C4, 0x5C6, 0x5C7, 0x5C8, 0x610, 0x61B,
        0x64B, 0x658, 0x659, 0x660, 0x670, 0x671, 0x6D6, 0x6DD,
        0x6E1, 0x6E5, 0x6E7, 0x6E9, 0x6ED, 0x6EE, 0x711, 0x712,
        0x730, 0x740, 0x7A6, 0x7B1, 0x816, 0x818, 0x81B, 0x824,
        0x825, 0x828, 0x829, 0x82D, 0x897, 0x898, 0x8D4, 0x8E0,
        0x8E3, 0x8EA, 0x8F0, 0x904, 0x93A, 0x93C, 0x93E, 0x94D,
        0x94E, 0x950, 0x955, 0x958, 0x962, 0x964, 0x981, 0x984,
        0x9BE, 0x9C5, 0x9C7, 0x9C9, 0x9CB, 0x9CD, 0x9D7, 0x9D8,
        0x9E2, 0x9E4, 0xA01, 0xA04, 0xA3E, 0xA43, 0xA47, 0xA49,
        0xA4B, 0xA4D, 0xA51, 0xA52, 0xA70, 0xA72, 0xA75, 0xA76,
        0xA81, 0xA84, 0xABE, 0xAC6, 0xAC7, 0xACA, 0xACB, 0xACD,
        0xAE2, 0xAE4, 0xAFA, 0xAFD, 0xB01, 0xB04, 0xB3E, 0xB45,
        0xB47, 0xB49, 0xB4B, 0xB4D, 0xB56, 0xB58, 0xB62, 0xB64,
        0xB82, 0xB83, 0xBBE, 0xBC3, 0xBC6, 0xBC9, 0xBCA, 0xBCD,
        0xBD7, 0xBD8, 0xC00, 0xC05, 0xC3E, 0xC45, 0xC46, 0xC49,
        0xC4A, 0xC4D, 0xC55, 0xC57, 0xC62, 0xC64, 0xC81, 0xC84,
        0xCBE, 0xCC5, 0xCC6, 0xCC9, 0xCCA, 0xCCD, 0xCD5, 0xCD7,
        0xCE2, 0xCE4, 0xCF3, 0xCF4, 0xD00, 0xD04, 0xD3E, 0xD45,
        0xD46, 0xD49, 0xD4A, 0xD4D, 0xD57, 0xD58, 0xD62, 0xD64,
        0xD81, 0xD84, 0xDCF, 0xDD5, 0xDD6, 0xDD7, 0xDD8, 0xDE0,
        0xDF2, 0xDF4, 0xE31, 0xE32, 0xE34, 0xE3B, 0xE4D, 0xE4E,
        0xEB1, 0xEB2, 0xEB4, 0xEBA, 0xEBB, 0xEBD, 0xECD, 0xECE,
        0xF71, 0xF84, 0xF8D, 0xF98, 0xF99, 0xFBD, 0x102B, 0x1037,
        0x1038, 0x1039, 0x103B, 0x103F, 0x1056, 0x105A, 0x105E, 0x1061,
        0x1062, 0x1065, 0x1067, 0x106E, 0x1071, 0x1075, 0x1082, 0x108E,
        0x108F, 0x1090, 0x109A, 0x109E, 0x1712, 0x1714, 0x1732, 0x1734,
        0x1752, 0x1754, 0x1772, 0x1774, 0x17B6, 0x17C9, 0x1885, 0x1887,
        0x18A9, 0x18AA, 0x1920, 0x192C, 0x1930, 0x1939, 0x1A17, 0x1A1C,
        0x1A55, 0x1A5F, 0x1A61, 0x1A75, 0x1ABF, 0x1AC1, 0x1ACC, 0x1ACF,
        0x1B00, 0x1B05, 0x1B35, 0x1B44, 0x1B80, 0x1B83, 0x1BA1, 0x1BAA,
        0x1BAC, 0x1BAE, 0x1BE7, 0x1BF2, 0x1C24, 0x1C37, 0x1DD3, 0x1DF5,
        0x24B6, 0x24EA, 0x2DE0, 0x2E00, 0xA674, 0xA67C, 0xA69E, 0xA6A0,
        0xA802, 0xA803, 0xA80B, 0xA80C, 0xA823, 0xA828, 0xA880, 0xA882,
        0xA8B4, 0xA8C4, 0xA8C5, 0xA8C6, 0xA8FF, 0xA900, 0xA926, 0xA92B,
        0xA947, 0xA953, 0xA980, 0xA984, 0xA9B4, 0xA9C0, 0xA9E5, 0xA9E6,
        0xAA29, 0xAA37, 0xAA43, 0xAA44, 0xAA4C, 0xAA4E, 0xAA7B, 0xAA7E,
        0xAAB0, 0xAAB1, 0xAAB2, 0xAAB5, 0xAAB7, 0xAAB9, 0xAABE, 0xAABF,
        0xAAEB, 0xAAF0, 0xAAF5, 0xAAF6, 0xABE3, 0xABEB, 0xF882, 0xF883,
        0xF89A, 0xF89F, 0xF8A2, 0xF8A8, 0xF8B8, 0xF8B9, 0xF8C1, 0xF8D7,
        0xFB1E, 0xFB1F, 0x10376, 0x1037B, 0x10A01, 0x10A04, 0x10A05, 0x10A07,
        0x10A0C, 0x10A10, 0x10D24, 0x10D28, 0x10D69, 0x10D6A, 0x10EAB, 0x10EAD,
        0x10EFA, 0x10EFD, 0x11000, 0x11003, 0x11038, 0x11046, 0x11073, 0x11075,
        0x11080, 0x11083, 0x110B0, 0x110B9, 0x110C2, 0x110C3, 0x11100, 0x11103,
        0x11127, 0x11133, 0x11145, 0x11147, 0x11180, 0x11183, 0x111B3, 0x111C0,
        0x111CE, 0x111D0, 0x1122C, 0x11235, 0x11237, 0x11238, 0x1123E, 0x1123F,
        0x11241, 0x11242, 0x112DF, 0x112E9, 0x11300, 0x11304, 0x1133E, 0x11345,
        0x11347, 0x11349, 0x1134B, 0x1134D, 0x11357, 0x11358, 0x11362, 0x11364,
        0x113B8, 0x113C1, 0x113C2, 0x113C3, 0x113C5, 0x113C6, 0x113C7, 0x113CB,
        0x113CC, 0x113CE, 0x11435, 0x11442, 0x11443, 0x11446, 0x114B0, 0x114C2,
        0x115AF, 0x115B6, 0x115B8, 0x115BF, 0x115DC, 0x115DE, 0x11630, 0x1163F,
        0x11640, 0x11641, 0x116AB, 0x116B6, 0x1171D, 0x1172B, 0x1182C, 0x11839,
        0x11930, 0x11936, 0x11937, 0x11939, 0x1193B, 0x1193D, 0x11940, 0x11941,
        0x11942, 0x11943, 0x119D1, 0x119D8, 0x119DA, 0x119E0, 0x119E4, 0x119E5,
        0x11A01, 0x11A0B, 0x11A35, 0x11A3A, 0x11A3B, 0x11A3F, 0x11A51, 0x11A5C,
        0x11A8A, 0x11A98, 0x11B60, 0x11B68, 0x11C2F, 0x11C37, 0x11C38, 0x11C3F,
        0x11C92, 0x11CA8, 0x11CA9, 0x11CB7, 0x11D31, 0x11D37, 0x11D3A, 0x11D3B,
        0x11D3C, 0x11D3E, 0x11D3F, 0x11D42, 0x11D43, 0x11D44, 0x11D47, 0x11D48,
        0x11D8A, 0x11D8F, 0x11D90, 0x11D92, 0x11D93, 0x11D97, 0x11EF3, 0x11EF7,
        0x11F00, 0x11F02, 0x11F03, 0x11F04, 0x11F34, 0x11F3B, 0x11F3E, 0x11F41,
        0x1611E, 0x1612F, 0x16F4F, 0x16F50, 0x16F51, 0x16F88, 0x16F8F, 0x16F93,
        0x16FF0, 0x16FF2, 0x1BC9E, 0x1BC9F, 0x1E000, 0x1E007, 0x1E008, 0x1E019,
        0x1E01B, 0x1E022, 0x1E023, 0x1E025, 0x1E026, 0x1E02B, 0x1E08F, 0x1E090,
        0x1E6E3, 0x1E6E4, 0x1E6E6, 0x1E6E7, 0x1E6EE, 0x1E6F0, 0x1E6F5, 0x1E6F6,
        0x1E947, 0x1E948, 0x1F130, 0x1F14A, 0x1F150, 0x1F16A, 0x1F170, 0x1F18A,
    ];
}
