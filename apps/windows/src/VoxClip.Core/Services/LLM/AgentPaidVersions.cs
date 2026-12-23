namespace VoxClip.Core.Services.LLM;

/// <summary>Paid versions on the change card (#129): a voice rewrite or a generated music bed as one of a change's
/// versions.</summary>
public static class AgentPaidVersions
{
    /// <summary>The one switch. While it is off, the agent is never told about paid versions, a reply that holds one is
    /// refused as before #129, and an unbought one in a saved project can't be generated. One already bought can still be
    /// placed.</summary>
    public static bool GenerationEnabled => Override.Value ?? false;

    /// <summary>Why an unbought paid version can't be generated or kept while the switch is off.</summary>
    public const string LaterReason = "Paid versions come later. Use Rewrite or Music for now.";

    /// <summary>Only tests turn the switch on.</summary>
    internal static readonly AsyncLocal<bool?> Override = new();
}
