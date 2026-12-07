# 0003. A picture sent to an outside agent is kept inside its conversation's record

- **Date:** 2026-12-06
- **Status:** Accepted (the owner asked for pictures to survive reopening).

## Context

Side keeps its own record of each conversation with an outside agent (`OutsideSessionLog`): one
JSON line per transcript entry, in a file that is archived (moved), restored (moved back) and
deleted by name as conversations are filed in History, reopened or their track removed. Pictures
attached in the composer are sent to the agent (ACP image blocks) and shown under the message,
but the record left them out, so a reopened conversation lost them.

A picture is at most 1568 px on its long side, JPEG at 0.85 (PNG when it has transparency), as
the composer encodes it: a JPEG is typically 100–400 KB, a PNG (a screenshot with an alpha
channel) can be a few MB; base64 adds a third.

## Decision

A picture is an `image` record whose text is the picture's bytes in base64, written in order with
the rest of the conversation.

Considered: each picture as a file beside the record (or in a shared folder keyed by its hash),
the record naming it. Smaller records, but every path that moves or deletes a record would also
have to move or delete its pictures, or sweep for unreferenced ones; a picture missed is a leak
or a broken reopen. Inline, a picture goes wherever its record goes, with no code on those paths.

## Consequences

- A record with pictures is larger, and reading it (reopening, listing History, which reads each
  archived record) decodes them. A hundred pictures is tens of MB or more: acceptable for now. If it isn't,
  move pictures out and give the record's move and delete paths their pictures too.
- An older Side reading a newer record skips `image` lines (an unknown kind fails to decode and
  that line is passed over), so it shows the conversation without its pictures.
