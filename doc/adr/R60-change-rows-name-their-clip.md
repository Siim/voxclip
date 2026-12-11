# ADR-R60: Change rows name their clip in schema v10

## Decision

An agent change row can store the `clipId` it changed and, after a revision, its `previousLabel`. Both are written only in project schema v10.

The writer picks the lowest version the content needs: v10 when any change row has `clipId` or `previousLabel`, v9 when the project has notes (ADR-R59), otherwise v8. V10 allows notes too. A v10 file whose change rows lose both fields is written at v9 with notes and at v8 without. It shares one unreleased v10 step with ADR-R61: the writer picks v10 when any v10 field from either is present. A change row's `decidedAt`, the time the creator last kept or undid it (#113), joins the same step: the writer picks v10 when any row has it, and readers refuse it below v10 with the other change-row fields.

Readers of v10 accept both fields. Readers refuse them in an older file. Builds that read up to v9 refuse a v10 file through their existing "made with a newer VoxClip" path.

## Alternatives

Adding the fields to v8 would make older builds reject the project as damaged, because both Cores refuse unknown change-row fields.

## Consequences

A project only moves to v10 once a change card records a clip, a revision or a creator's Keep or Undo. A v8 project without those rows saves byte-identical.
