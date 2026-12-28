# Journal events and capture-part durability

A loss is shared audio or screen material that will not reach the journal. Loss and diagnostic records are retained for diagnostics export only; they do not surface as an owner-facing notice on the Home status pill, the status view, on this device, or widgets.

Events live in `AppGroup/JournalEvents`: one file per loss and one file per diagnostic or imported row. The broadcast extension and the app use the same directory. A chunk under 0.1 seconds is a diagnostic. A file whose size cannot be read stays on disk and is not an event. A store failure does not stop capture: the new material is written under a fresh name. Every kept or numbered part (`screen.mp4.part`, `screen-audio.m4a.part`, and their siblings) stays until a later pass records it and then deletes it. A directory is not removed while one of those parts is still unrecorded, except by the owner's own removal. Replacing an existing final records that file when it existed and is not an identical copy. When the existing final cannot be recorded or measured, both files stay where they are and screen recording goes on to the next window: the old final is delivered, and the window kept beside it is recorded as a loss when the segment is handed to transfer.

When the phone made no audio for a window (phone audio was not used, or it ended with nothing to deliver), the broadcast's own audio is delivered as the segment's audio, and the segment's length comes from the window, not from a discarded phone clip. A phone audio file that failed to finalize is resolved first; if it turns out to be missing, the broadcast's audio is delivered instead. When the phone's own audio for a window was delivered, the broadcast's audio of the same window is a second copy: it is removed and recorded as a diagnostic, never a loss.

A delivered segment is never sent again. A leftover directory of a delivered segment is retired on a later pass, and until then it is not counted as waiting or listed as failed. One segment that cannot be retired yet does not hold up the others.

Removing something on this phone, or removing a segment's screen content, is recorded as the owner's removal, a diagnostic and never a loss, and it removes everything the owner asked to remove, kept parts included, even when the event store cannot be written.

Imported interruption files are dated at import for retention and keep the record's own time in the diagnostics export. Importing them again does not count them twice. Each record is written on its own, so other writes are not held up by the import. The source files stay. Nothing under the Caches root is deleted.

The last journal identity is `journal-identity.json`. It is the instance id and the normalized CA fingerprint, not the phone's client certificate, so pairing the same journal again leaves `journalIdentityEpoch` unchanged. Unpairing does not erase it. Switching between two distinct known journals advances `journalIdentityEpoch` in memory immediately and persists `journal-identity.json` best-effort; a later startup while paired reconciles stale on-disk identity.

Retention strictly enforces 30 days and the store caps (`lossCap = 500`, `diagnosticCap = 1000`). Diagnostics keep a collapsed row until 30 days after its last occurrence, and losses expire 30 days after the day they were found.
