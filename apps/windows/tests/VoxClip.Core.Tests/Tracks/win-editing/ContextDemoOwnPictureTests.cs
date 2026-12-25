using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Shared;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

/// <summary>The creator's own picture, placed on a Mac through Context demo (doc/spec/context-demo.md, "Your own picture"): the shared
/// fit vectors for 16:9, 9:16 and 1:1 (Mac ContextDemoOwnPictureTests), and a v4 project holding one opens and saves unchanged.</summary>
public sealed class ContextDemoOwnPictureTests
{
    [Fact]
    public void TheWholePictureShowsInEveryShape()
    {
        using var vectors = JsonDocument.Parse(FixtureLoader.ReadText("fixtures/context-demo/picture-fit.json"));
        var root = vectors.RootElement;
        Assert.Equal(ContextDemoOwnPicture.Locator, root.GetProperty("locator").GetString());
        var outputs = root.GetProperty("outputs").EnumerateObject().ToList();
        Assert.True(outputs.Select(output => output.Name).ToHashSet().SetEquals(["16:9", "9:16", "1:1"]));
        var checkedCount = 0;
        foreach (var item in root.GetProperty("cases").EnumerateArray())
        {
            var picture = item.GetProperty("picture");
            double width = picture.GetProperty("width").GetDouble(), height = picture.GetProperty("height").GetDouble();
            foreach (var output in outputs)
            {
                var expected = item.GetProperty("expected").GetProperty(output.Name);
                var frame = ContextDemoOwnPicture.Fit(width, height, output.Value.GetProperty("width").GetDouble(), output.Value.GetProperty("height").GetDouble());
                Assert.Equal(expected.GetProperty("x").GetDouble(), frame.X, 1e-6);
                Assert.Equal(expected.GetProperty("y").GetDouble(), frame.Y, 1e-6);
                Assert.Equal(expected.GetProperty("width").GetDouble(), frame.Width, 1e-6);
                Assert.Equal(expected.GetProperty("height").GetDouble(), frame.Height, 1e-6);
                checkedCount++;
            }
        }
        Assert.Equal(root.GetProperty("cases").GetArrayLength() * 3, checkedCount);
    }

    [Fact]
    public void AV4ProjectHoldsThePictureAsADesktopTargetWithoutANewVersion()
    {
        var document = JsonNode.Parse(FixtureLoader.ReadText("fixtures/context-demo/v4-project.voxclip"))!.AsObject();
        document["contextDemo"]!["assets"]![0]!["target"] = new JsonObject
        {
            ["kind"] = "desktopApp", ["displayName"] = "Picture", ["locator"] = ContextDemoOwnPicture.Locator
        };
        var project = ProjectSerialization.Deserialize(document.ToJsonString());
        Assert.Equal(4, project.SchemaVersion);
        var asset = Assert.Single(project.ContextDemo!.Assets);
        Assert.True(ContextDemoOwnPicture.IsPicture(asset.Target));
        var encoded = ProjectSerialization.Serialize(project);
        Assert.Equal(encoded, ProjectSerialization.Serialize(ProjectSerialization.Deserialize(encoded)));
        Assert.False(ContextDemoOwnPicture.IsPicture(new(ContextDemoTargetKind.DesktopApp, "Preview", "com.apple.Preview")));
        Assert.False(ContextDemoOwnPicture.IsPicture(new(ContextDemoTargetKind.WebPage, "x", ContextDemoOwnPicture.Locator)));
    }
}
