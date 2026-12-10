# ADR-R59: Notes are part of the project

## Decision

Store creator notes in the `.voxclip` file under `notes`. Each note has a stable id, recording key, source-local start and optional end in seconds, text, a spoken flag and the original UTC creation time.

Write schema v9 only while at least one note exists. When the last note is removed from a v9 project, write v8. A v8 reader refuses a v9 file before validating its contents.

A confirmed relink moves the recording's notes to the new recording key. Removing a recording removes its notes.

## Alternatives

An external notes file could be lost when moving a project. Treating every note as a chat message would send information before the creator asks for an edit.

## Consequences

Notes travel with the edit. Saving a note sends nothing. Chat and clip planning include the notes as context when the creator makes a request.
