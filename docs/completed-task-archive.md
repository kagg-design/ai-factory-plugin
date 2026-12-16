# Completed task history

`factory status` reports distinct task IDs with a production or development
outcome across `archive/completed-tasks.jsonl` and live `done` tasks. A task
already present in both counts once. Rejected rows are retained for audit and
excluded from COMPLETED. `factory status done --limit 25` lists the newest
completion rows; default limit is 50, allowed range 1–1000. Multiple commits for
a reopened task remain separate history rows, with one distinct completed ID.
If the archive is absent, status explicitly labels the figure as live-only and
points to `factory archive:seed`.

## Storage and recovery

Each UTF-8 JSONL row contains exactly `id`, `title`, `outcome`, `commit`,
`landedAt`, `attempts`, `source`, and `archivedAt`. Newer completed rows may
also contain `approvalSource`, `reviewedAt`, and `approvedAt` for attention
statistics; old rows remain valid and missing values stay unknown. The source
is a compact adapter/ID/URL object. Titles and source metadata are bounded so each serialized
row, including its newline, stays below 1,024 bytes. IDs and commits are never
truncated. Briefs, plans, review text, and worker results are not copied.

`factory stats [--days N]` reads the archive and current state for a recent
completion count, approval-source coverage, review-to-GO wait percentiles, and
approved tasks waiting for publication. It defaults to 14 days. Historical
rows without the optional attention fields stay in the completed count with
an unknown approval source; they do not contribute invented wait times.

Cleanup appends after artifact removal, when recording `done`. Both retained
and discarded rejection paths append a rejected summary. These writes use the
existing project mutex and deduplicate by `(id, commit)`. The append is flushed
before the terminal ledger write; a failure between them leaves recoverable
history, and retrying does not duplicate the row. Interrupted cleanup before
finalization has no completion row. Archive operations never rewrite existing
bytes. Readers skip malformed rows with a warning; a subsequent append separates
an incomplete tail with a newline while retaining the original bytes.

Run `factory archive:seed --preview` to inspect the proposed union, then
`factory archive:seed` to append it. The command reads the two named recovery
snapshots, `archive/completed-tasks.json`, live terminal tasks, and all reachable
`fix(<id>):` / `feat(<id>):` subjects from the locally available production ref
(development ref for projects without production). Fetch the publication ref
first if it is unavailable or stale. The seeder does not fetch or change Git.
Only `done` and `rejected` snapshot tasks are eligible. Short commit hashes are
resolved locally when possible. Existing archive rows win on an identical key.
Repeat seeding with unchanged sources leaves the file byte-for-byte identical.

Project-specific recovery snapshots and known nonimplementation commits belong in
the private project config, not in the plugin. Set `archiveSeed.recoveryFiles` to
`state.json.*` filenames in that project's private data directory, and set
`archiveSeed.excludedCommits` to full Git SHAs that must be ignored. Both lists
default to empty. The current `state.json` and legacy
`archive/completed-tasks.json` are always considered when present.

Git-derived `landedAt` uses the commit timestamp, which is not necessarily the
publication time. Snapshot rows prefer publication or integration audit times
and then task update time. Unknown commit values are null. The seeder never
modifies recovery sources. Use `factory archive:seed --preview` to inspect the
proposed rows before appending them.
