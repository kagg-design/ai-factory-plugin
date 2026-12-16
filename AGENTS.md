# Repository safety

The ignored `runtime/` directory may contain live factory state, session
metadata, logs, and project configuration. Never delete, move, recreate, or
bulk-clean it as repository housekeeping. Do not run `git clean -x`, `git clean
-X`, or an equivalent ignored-file cleanup in this repository.

Use the factory's scoped cleanup commands only when the user explicitly asks to
remove factory state. Inspect the exact location first with `factory runtime`.

# Commit attribution

For every new commit in this repository that includes work contributed by Codex,
keep the configured human author and append this trailer exactly once at the end
of the commit message:

Co-authored-by: Codex <noreply@openai.com>

Do not add the trailer to work Codex did not contribute to. Preserve other
commit-message trailers. Rewrite historical commits only on explicit request.
