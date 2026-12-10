# ADR-R59: Notes are part of the project

## Decision

Store creator notes in the `.voxclip` file under `notes`. Each note has a stable id, recording key, source-local start and optional end in seconds, text, a spoken flag and the original UTC creation time.

Project saves write schema v9 while at least one note exists and v8 otherwise, even when the editor opened an older file and has not reopened it since adding or deleting notes. A v8 reader refuses a v9 file before validating its contents.

A v2 project with Voice Lab segments pending review stays at v2 on saves that don't otherwise require a newer schema. Adding notes does not bypass the existing Voice Lab migration guard.

A confirmed relink moves the recording's notes to the new recording key. Removing a recording removes its notes.

## Alternatives

An external notes file could be lost when moving a project. Treating every note as a chat message would send information before the creator asks for an edit.

## Consequences

Notes travel with the edit. Saving a note sends nothing. Chat and clip planning include the notes as context when the creator makes a request.
