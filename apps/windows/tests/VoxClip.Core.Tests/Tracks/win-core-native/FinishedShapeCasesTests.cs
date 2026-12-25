using System.Text.Json;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinCoreNative;

/// <summary>read_frames with picture finished checks the shape of its arguments first, in the Mac's order, with the Mac's
/// refusals, and only then answers needsMac (review cause 7, <c>shared/fixtures/agent-chat/finished-shape-cases.json</c>).</summary>
public sealed class FinishedShapeCasesTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;

    [Fact]
    public async Task EveryCaseIsRefusedAsOnTheMacOrNeedsTheMac()
    {
        using var fixture = FixtureLoader.ReadJson("fixtures/agent-chat/finished-shape-cases.json");
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/" + fixture.RootElement.GetProperty("project").GetString()));
        foreach (var item in fixture.RootElement.GetProperty("cases").EnumerateArray())
        {
            var name = item.GetProperty("name").GetString();
            var expected = item.GetProperty("refusal");
            string? refusal = null;
            HarnessResult? result = null;
            try { result = await HarnessTools.Call(HarnessTool.ReadFrames, item.GetProperty("args"), project, FixtureLoader.SharedRoot, chat: false, ct: Cancellation); }
            catch (HarnessException error) { refusal = error.Message; }
            if (expected.ValueKind == JsonValueKind.Null)
            {
                Assert.True(refusal is null, $"{name}: {refusal}");
                Assert.Equal(HarnessTools.FinishedNeedsMacText, result!.Fields["needsMac"]?.GetValue<string>());
            }
            else Assert.True(expected.GetString() == refusal, $"{name}: {refusal}");
        }
    }
}
