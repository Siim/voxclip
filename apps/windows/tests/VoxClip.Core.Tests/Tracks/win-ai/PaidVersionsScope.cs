using VoxClip.Core.Services.LLM;

namespace VoxClip.Core.Tests.Tracks.WinAi;

/// <summary>Runs the rest of a test as if paid versions on the change card were released, or not
/// (<see cref="AgentPaidVersions.GenerationEnabled"/>).</summary>
internal sealed class PaidVersionsScope : IDisposable
{
    private readonly bool? before = AgentPaidVersions.Override.Value;
    internal PaidVersionsScope(bool on) => AgentPaidVersions.Override.Value = on;
    public void Dispose() => AgentPaidVersions.Override.Value = before;
}
