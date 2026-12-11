using System.Text.Json.Nodes;
using System.Text.Json;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.Settings;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

public sealed class SkillLibraryTests
{
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void RecoversInterruptedSavesAtTheCommitPoint(bool holdPendingArchive)
    {
        if (holdPendingArchive && !OperatingSystem.IsWindows()) return;
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/skills/editor.json"))!;
        var own = vector["own"]!.GetValue<string>();
        var retained = vector["retained"]!.GetValue<int>();
        foreach (var crash in vector["saveRecovery"]!.AsArray())
        {
            var step = crash!["afterStep"]!.GetValue<int>();
            var committed = crash["committed"]!.GetValue<bool>();
            if (holdPendingArchive && step != 2) continue;
            var root = Directory.CreateTempSubdirectory();
            try
            {
                var store = new SkillEditorStore(Path.Combine(root.FullName, "shared"), root.FullName);
                var name = store.Save(own, creating: true);
                for (var revision = 1; revision <= retained; revision++) store.Save(own + $"Beat {revision}.\n", editing: name);
                var folder = Path.Combine(root.FullName, "skills", name);
                var file = Path.Combine(folder, "SKILL.md");
                var versions = Path.Combine(folder, "versions");
                var previous = File.ReadAllText(file);
                var next = own + "New beat.\n";
                var version = retained + 1;
                var pending = Path.Combine(versions, $".pending-{version}.tmp");
                File.Move(Path.Combine(versions, "1.md"), Path.Combine(versions, ".retired-1.tmp"));
                if (step >= 2) File.WriteAllText(pending, previous);
                if (step >= 3) File.WriteAllText(file, next);
                if (step >= 4) File.Move(pending, Path.Combine(versions, $"{version}.md"));

                SkillEditorStore.Version[] history;
                using (holdPendingArchive ? File.Open(pending, FileMode.Open, FileAccess.Read, FileShare.Read) : null)
                    history = store.History(name).ToArray();
                var newest = committed ? version : retained;
                Assert.Equal(Enumerable.Range(newest - retained + 1, retained).Reverse(), history.Select(item => item.Number));
                Assert.Equal(own + $"Beat {newest - 1}.\n", history[0].Markdown);
                Assert.Equal(committed ? next : previous, File.ReadAllText(file));
                Assert.Equal(history, store.History(name).ToArray());
                Assert.Equal(retained, Directory.GetFiles(versions).Length);
            }
            finally { root.Delete(recursive: true); }
        }
    }

    [Fact]
    public void FailedSaveKeepsTheCurrentSkillAndItsHistory()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/skills/editor.json"))!;
        var original = vector["own"]!.GetValue<string>();
        var retained = vector["retained"]!.GetValue<int>();
        var root = Directory.CreateTempSubdirectory();
        var store = new SkillEditorStore(Path.Combine(root.FullName, "shared"), root.FullName);
        try
        {
            var name = store.Save(original, creating: true);
            for (var revision = 1; revision <= retained; revision++) store.Save(original + $"Beat {revision}.\n", editing: name);
            var file = Path.Combine(root.FullName, "skills", name, "SKILL.md");
            var current = File.ReadAllText(file);
            var history = store.History(name);
            var versionFiles = Directory.GetFileSystemEntries(Path.Combine(Path.GetDirectoryName(file)!, "versions")).Order().ToArray();
            var proposed = original + vector["failedSaveSuffix"]!.GetValue<string>();
            if (OperatingSystem.IsWindows())
            {
                using var locked = File.Open(file, FileMode.Open, FileAccess.Read, FileShare.Read);
                // Replacing a file another reader holds fails as either an I/O or an access error on Windows.
                var failure = Record.Exception(() => store.Save(proposed, editing: name));
                Assert.True(failure is IOException or UnauthorizedAccessException or SkillEditorStore.EditException, failure?.ToString());
            }
            else if (OperatingSystem.IsMacOS())
            {
                SetMacFlag(file, "uchg");
                try { Assert.NotNull(Record.Exception(() => store.Save(proposed, editing: name))); }
                finally { SetMacFlag(file, "nouchg"); }
            }
            else return;
            Assert.Equal(retained, history.Count);
            Assert.Equal(history.ToArray(), store.History(name).ToArray());
            Assert.Equal(current, File.ReadAllText(file));
            Assert.Equal(versionFiles, Directory.GetFileSystemEntries(Path.Combine(Path.GetDirectoryName(file)!, "versions")).Order().ToArray());
        }
        finally { root.Delete(recursive: true); }
    }

    private static void SetMacFlag(string file, string flag)
    {
        using var process = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("/usr/bin/chflags")
        {
            ArgumentList = { flag, file },
        })!;
        process.WaitForExit();
        Assert.Equal(0, process.ExitCode);
    }

    [Fact]
    public void RotatesAReadOnlyVersionAndRefusesToSaveOverALockedHistory()
    {
        var root = Directory.CreateTempSubdirectory();
        var data = Path.Combine(root.FullName, "data");
        var store = new SkillEditorStore(Path.Combine(root.FullName, "shared"), data);
        var markdown = SkillEditorStore.Template;
        var name = store.Save(markdown, creating: true);
        var versions = Path.Combine(data, "skills", name, "versions");
        var oldest = Path.Combine(versions, "1.md");
        try
        {
            for (var revision = 1; revision <= 20; revision++) store.Save(markdown + $"\nBeat {revision}.", editing: name);
            File.SetAttributes(oldest, File.GetAttributes(oldest) | FileAttributes.ReadOnly);
            var current = markdown + "\nFinished pacing.";
            Assert.Equal(20, store.History(name).Count);
            store.Save(current, editing: name);
            Assert.False(File.Exists(oldest));
            Assert.Equal(20, store.History(name).Count);

            var history = store.History(name).ToArray();
            var historyFiles = Directory.GetFileSystemEntries(versions).Order().ToArray();
            var currentFile = Path.Combine(Path.GetDirectoryName(versions)!, "SKILL.md");
            var retired = Path.Combine(versions, "2.md");
            if (OperatingSystem.IsWindows())
            {
                using (File.Open(retired, FileMode.Open, FileAccess.Read, FileShare.Read)) ExpectArchiveFailure();
                using var watcher = File.Open(currentFile, FileMode.Open, FileAccess.Read, FileShare.Read);
                ExpectCurrentFailure();
            }
            else if (OperatingSystem.IsMacOS())
            {
                SetMacFlag(retired, "uchg");
                try { ExpectArchiveFailure(); }
                finally { SetMacFlag(retired, "nouchg"); }
                SetMacFlag(currentFile, "uchg");
                try { ExpectCurrentFailure(); }
                finally { SetMacFlag(currentFile, "nouchg"); }
            }

            void ExpectArchiveFailure()
            {
                var error = Assert.Throws<SkillEditorStore.EditException>(() => store.Save(markdown, editing: name));
                Assert.Equal("VoxClip couldn't remove the oldest skill version.", error.Message);
                ExpectUnchanged();
            }

            void ExpectCurrentFailure()
            {
                var error = Record.Exception(() => store.Save(markdown, editing: name));
                Assert.True(error is IOException or UnauthorizedAccessException);
                Assert.IsNotType<SkillEditorStore.EditException>(error);
                ExpectUnchanged();
            }

            void ExpectUnchanged()
            {
                Assert.Equal(historyFiles, Directory.GetFileSystemEntries(versions).Order().ToArray());
                Assert.Equal(history, store.History(name).ToArray());
                Assert.Equal(current, File.ReadAllText(currentFile));
            }
        }
        finally
        {
            if (File.Exists(oldest)) File.SetAttributes(oldest, FileAttributes.Normal);
            root.Delete(recursive: true);
        }
    }

    [Fact]
    public void UnavailableDuplicateDoesNotHideTheShippedBinding()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/skills/editor.json"))!;
        var duplicate = vector["duplicateBinding"]!;
        var duplicateName = duplicate["name"]!.GetValue<string>();
        var shipped = new Dictionary<string, string> { ["sample-recipe"] = vector["shipped"]!.GetValue<string>() };
        var creator = new Dictionary<string, string>
        {
            ["sample-recipe"] = vector["unboundOverride"]!.GetValue<string>(),
            [duplicateName] = duplicate["valid"]!.GetValue<string>()
        };
        var shippedOff = new Dictionary<string, SkillLibrary.Preference> { ["sample-recipe"] = new(Enabled: false) };
        Assert.Equal(duplicateName, new SkillLibrary(shipped, creator, shippedOff).Bind(SkillLibrary.ClaudeMode)?.Skill.Name);
        var off = new SkillLibrary(shipped, creator, new Dictionary<string, SkillLibrary.Preference>(shippedOff) { [duplicateName] = new(Enabled: false) });
        var invalid = new SkillLibrary(shipped, new Dictionary<string, string>(creator) { [duplicateName] = duplicate["invalid"]!.GetValue<string>() }, shippedOff);
        foreach (var library in new[] { off, invalid })
        {
            var fallback = library.Bind(SkillLibrary.ClaudeMode);
            Assert.Equal("sample-recipe", fallback?.Skill.Name);
            Assert.Equal(vector["fallback"]!.GetValue<string>(), fallback?.Notice);
        }
    }

    [Fact]
    public void ShowsWhenTheArchivedTextWasSaved()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/skills/editor.json"))!;
        var markdown = vector["own"]!.GetValue<string>();
        var saved = DateTimeOffset.FromUnixTimeSeconds(vector["savedAtUnixSeconds"]!.GetValue<long>()).UtcDateTime;
        var root = Directory.CreateTempSubdirectory();
        try
        {
            var data = Path.Combine(root.FullName, "data");
            var store = new SkillEditorStore(Path.Combine(root.FullName, "shared"), data);
            var name = store.Save(markdown, creating: true);
            File.SetLastWriteTimeUtc(Path.Combine(data, "skills", name, "SKILL.md"), saved);
            store.Save(markdown + "A subsequent edit.", editing: name);
            Assert.Equal(saved, store.History(name)[0].Modified);
        }
        finally { root.Delete(recursive: true); }
    }

    [Fact]
    public void ReplacesTheShippedBindingAndFallsBackForAnUnavailableOverride()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/skills/editor.json"))!;
        string Text(string key) => vector[key]!.GetValue<string>();
        var shipped = new Dictionary<string, string> { ["sample-recipe"] = Text("shipped") };
        var creator = new Dictionary<string, string> { ["sample-recipe"] = Text("unboundOverride") };
        Assert.Null(new SkillLibrary(shipped, creator).Bind(SkillLibrary.ClaudeMode));
        var preferences = new Dictionary<string, SkillLibrary.Preference> { ["sample-recipe"] = new(false, false) };
        var disabled = new SkillLibrary(shipped, creator, preferences).Bind(SkillLibrary.ClaudeMode);
        Assert.Equal(Text("fallback"), disabled?.Notice);
        Assert.Equal("Shipped beats.", disabled?.Skill.Text);
        creator["sample-recipe"] = Text("invalidOverride");
        var invalid = new SkillLibrary(shipped, creator).Bind(SkillLibrary.ClaudeMode);
        Assert.Equal(Text("invalidFallback"), invalid?.Notice);
        Assert.Equal("Shipped beats.", invalid?.Skill.Text);

        var movedAction = Text("movedAction");
        Dictionary<string, string> Moved(string key) => new()
        {
            ["sample-recipe"] = Text(key).Replace("category: Clips\n", $"category: Clips\nruns: {movedAction}\n"),
        };
        var movedEnabled = new SkillLibrary(shipped, Moved("unboundOverride"));
        Assert.Null(movedEnabled.Bind(SkillLibrary.ClaudeMode));
        Assert.Equal("Use the alternate beat.", movedEnabled.Bind(movedAction)?.Skill.Text);
        var movedDisabled = new SkillLibrary(shipped, Moved("unboundOverride"), preferences);
        var movedInvalid = new SkillLibrary(shipped, Moved("invalidOverride"));
        foreach (var (library, notice) in new[] { (movedDisabled, Text("fallback")), (movedInvalid, Text("invalidFallback")) })
        {
            var fallback = library.Bind(SkillLibrary.ClaudeMode);
            Assert.Equal(notice, fallback?.Notice);
            Assert.Equal("Shipped beats.", fallback?.Skill.Text);
            Assert.Null(library.Bind(movedAction));
        }
    }

    [Fact]
    public void RefusesWritesThroughAnAliasAboveTheDataDirectory()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/skills/editor.json"))!;
        var relative = vector["aliasedData"]!.GetValue<string>();
        var root = Directory.CreateTempSubdirectory();
        var real = Path.Combine(root.FullName, "real");
        var alias = Path.Combine(root.FullName, "alias");
        try
        {
            var actualData = Directory.CreateDirectory(Path.Combine(real, relative));
            if (OperatingSystem.IsWindows())
            {
                using var junction = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(
                    "cmd.exe", $"/d /c mklink /J \"{alias}\" \"{real}\"") { UseShellExecute = false })!;
                Assert.True(junction.WaitForExit(5_000));
                Assert.Equal(0, junction.ExitCode);
            }
            else Directory.CreateSymbolicLink(alias, real);
            var store = new SkillEditorStore(Path.Combine(real, "shared"), Path.Combine(alias, relative));
            Assert.Throws<SkillEditorStore.EditException>(() => store.Save(vector["own"]!.GetValue<string>(), creating: true));
            Assert.Empty(actualData.EnumerateFileSystemInfos());
        }
        finally
        {
            // Remove the link itself first: a recursive delete refuses to walk into a Windows junction.
            if (Directory.Exists(alias)) new DirectoryInfo(alias).Delete();
            root.Delete(recursive: true);
        }
    }

    [Fact]
    public void EditsLibraryWithoutTouchingShippedSkills()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/skills/editor.json"))!;
        string Text(string key) => vector[key]!.GetValue<string>();
        var root = Directory.CreateTempSubdirectory();
        try
        {
            var shared = Path.Combine(root.FullName, "shared");
            var data = Path.Combine(root.FullName, "data");
            var folder = Directory.CreateDirectory(Path.Combine(shared, "skills", "sample-recipe"));
            var file = Path.Combine(folder.FullName, "SKILL.md");
            File.WriteAllText(file, Text("shipped"));
            var store = new SkillEditorStore(shared, data);
            Assert.Throws<SkillEditorStore.EditException>(() => store.Save(Text("invalid")));
            var collision = vector["collision"]!;
            string Collision(string key) => collision[key]!.GetValue<string>();
            var collisionFile = Path.Combine(Directory.CreateDirectory(Path.Combine(data, "skills", Collision("folder"))).FullName, "SKILL.md");
            var collisionText = Text("own").Replace($"name: {Collision("folder")}", $"name: {Collision("header")}");
            File.WriteAllText(collisionFile, collisionText);
            Assert.Equal(Collision("error"), Assert.Throws<SkillEditorStore.EditException>(() => store.Save(Text("own"), creating: true)).Message);
            Assert.Equal(Collision("error"), Assert.Throws<SkillEditorStore.EditException>(() => store.Save(Text("own"), editing: Collision("header"))).Message);
            Assert.Equal(collisionText, File.ReadAllText(collisionFile));
            store.Save(Text("own"), editing: Collision("folder"));
            Assert.Equal(collisionText, store.History(Collision("folder"))[0].Markdown);
            store.Save(Text("own"));
            var saves = vector["saves"]!.GetValue<int>();
            var retained = vector["retained"]!.GetValue<int>();
            for (var revision = 1; revision <= saves; revision++) store.Save(Text("shipped") + $"Beat {revision}.\n");
            var versions = store.History("sample-recipe");
            Assert.Equal(Enumerable.Range(saves - retained + 1, retained).Reverse(), versions.Select(version => version.Number));
            store.Restore("sample-recipe", versions[^1].Number);
            Assert.Equal(saves + 1, store.History("sample-recipe")[0].Number);
            Assert.Equal(versions[^1].Markdown, store.Library().Entries.Single(entry => entry.Name == "sample-recipe").Markdown);

            store.SetPreference("sample-recipe", new(true, true));
            Assert.Equal("sample-recipe", store.Library().Matching("")[0].Name);
            var preferences = vector["preferences"]!.Deserialize<Dictionary<string, SkillLibrary.Preference>>()!;
            foreach (var (name, value) in preferences) store.SetPreference(name, value);
            using var payload = JsonDocument.Parse(File.ReadAllText(Path.Combine(data, "skills", "preferences.json")));
            Assert.True(JsonNode.DeepEquals(JsonNode.Parse(payload.RootElement.GetRawText()), vector["preferences"]));
            var disabled = store.Library();
            Assert.Equal(new[] { "a-draft" }, disabled.Matching("").Select(entry => entry.Name));
            Assert.Equal(Text("fallback"), disabled.Bind(SkillLibrary.ClaudeMode)?.Notice);
            Assert.Equal("Shipped beats.", disabled.Bind(SkillLibrary.ClaudeMode)?.Skill.Text);
            store.Reset("sample-recipe");
            Assert.Equal(retained, store.History("sample-recipe").Count);
            Assert.False(store.Library().Entries.Single(entry => entry.Name == "sample-recipe").IsOverride);
            Assert.Equal(Text("shipped"), File.ReadAllText(file));
            var lastVersion = store.History("sample-recipe")[0].Number;
            store.Save(Text("shipped"), editing: "sample-recipe");
            store.Reset("sample-recipe");
            var resetVersion = store.History("sample-recipe")[0];
            Assert.Equal(lastVersion + 1, resetVersion.Number);
            Assert.Equal(Text("shipped"), resetVersion.Markdown);
        }
        finally { root.Delete(recursive: true); }
    }

    [Fact]
    public void ResolvesBoundSkills()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/skills/bindings.json"))!;
        static Dictionary<string, string> Read(JsonNode node) => node.AsObject().ToDictionary(pair => pair.Key, pair => pair.Value!.GetValue<string>());
        Assert.Equal(vector["runs"]!.AsArray().Select(value => (string?)value).Order(), SkillLibrary.Runs.Order());
        foreach (var example in vector["cases"]!.AsArray())
        {
            var preferences = example!["preferences"]?.Deserialize<Dictionary<string, SkillLibrary.Preference>>();
            var library = new SkillLibrary(Read(vector["shipped"]!), Read(example["creator"]!), preferences);
            var binding = library.Bind((string)example["action"]!, (string?)example["preferred"]);
            Assert.Equal((string?)example["text"], binding?.Skill.Text);
            Assert.Equal((bool)example["fallback"]!, binding?.Notice is not null);
            if ((string?)example["notice"] is { } notice) Assert.Equal(notice, binding?.Notice);
            if ((string?)example["invalid"] is { } invalid)
                Assert.NotNull(Assert.Single(library.Entries, entry => entry.Name == invalid).Reason);
        }
    }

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
