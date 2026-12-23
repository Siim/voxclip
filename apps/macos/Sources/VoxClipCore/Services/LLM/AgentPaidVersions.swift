/// Paid versions on the change card (#129): a voice rewrite or a generated music bed as one of a change's versions.
public enum AgentPaidVersions {
    /// The one switch. While it is off, the agent is never told about paid versions, a reply that holds one is refused as
    /// before #129, and an unbought one in a saved project can't be generated. One already bought can still be placed.
    public static var generationEnabled: Bool { override ?? false }

    /// Why an unbought paid version can't be generated or kept while the switch is off.
    public static let laterReason = "Paid versions come later. Use Rewrite or Music for now."

    /// Only tests turn the switch on.
    @TaskLocal package static var override: Bool?
}
