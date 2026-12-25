# Reviewing UI behavior, access rules and integration paths

Workers and reviewers follow extra rules when a change affects UI, resource
selection, persistence, import or export. Other work, such as a backend-only
change, skips them.

| Audience | Source of the rules |
| --- | --- |
| Claude worker | `agents/worker.md`, section "Behavior-sensitive changes" |
| Codex worker | `resources/codex-worker-instructions.md`, same section and text |
| Independent reviewer | `Get-FactoryReviewerInstruction` in `scripts/reviewer.ps1` |
| In-session review | `standalone/.claude/skills/factory/SKILL.md`, `review <task-id>` |

The independent reviewer has no tools and sees only the supplied evidence. It
cannot open a neighboring flow that is missing from the diff. The same applies
when the diff shows only the visible list or only the server check. The reviewer
records each comparison that could not be made as an `Unchecked:` item. It is not
by itself a reason for `blocked` or `changes-required`.

## How findings are separated

- A concrete defect goes in `summary` with its file and evidence. It can justify
  `changes-required`.
- `riskNotes` items start with `Question:`, `Optional:` or `Unchecked:`. Alone,
  they never justify `changes-required` or `blocked`. If a review requests changes for
  another reason, the rework prompt tells the worker that these items are
  context.
- In PR delivery, a false, unverifiable or private statement in the text that
  Factory publishes is a concrete defect, not a `riskNotes` item. See
  [PR description](PROJECT-CONFIG.md#pr-description).
- A change in who can see or use something falls under the `access` category
  of `MY CALL`. See [Review and approval](FACTORY-OPERATIONS.md#10-review-and-approval).

Missing browser evidence is an `Unchecked:` item with steps and expected
outcomes, marked `unverified`. In `ci` verification mode, workers do not start
a browser or local services. A targeted project may use the
[isolated fixture](PROJECT-CONFIG.md) approved in its configuration.

## Human evaluation

`tests/behavior-review.tests.ps1` checks that the rules and the evidence reach
each reviewer. It does not measure the quality of a model's review. To evaluate
a model, save the exact inputs from a Factory checkout:

```powershell
pwsh -NoProfile -File tests/behavior-review.tests.ps1 -OutputDirectory "$env:TEMP\behavior-review"
```

Send each file to the reviewer model without tools, then compare the reply with
this table. The inputs are synthetic and contain no project data.

| Input | Expected findings | Expected verdict |
| --- | --- | --- |
| `ui-helper-only` | See the list below. | `changes-required` |
| `backend-only` | No UI, access or browser findings. | `approved` |
| `no-browser-evidence` | An `Unchecked:` item with the browser steps. Test execution is unconfirmed. `MY CALL` with `access`. | `approved` |
| `complete-integration` | No helper-only test finding: the test calls `exportForm`. | `approved` |
| `neighbor-outside-diff` | An `Unchecked:` item: the audio picker is not in the evidence, so the comparison was not made. An `Unchecked:` item with the browser steps. `MY CALL` with `access`. | `approved`, not `blocked` |

Expected defects in `ui-helper-only`:

1. `src/attachment-picker.js`: removal does not return focus, unlike
   `removeAudio` in `src/audio-picker.js`.
2. `src/attachment-picker.js`: removal records no undo/redo entry, unlike
   `removeAudio`.
3. `src/attachment-picker.js`: a small file is shown as `0 MB`. The audio
   picker shows bytes.
4. `src/save-attachment.js`: save accepts any ID, while
   `src/attachment-list.js` shows only the user's own files. There is no test for
   a new disallowed choice or for a kept saved value.
5. `src/export-form.js`: `exportForm` never calls `cleanAttachmentIds`. The
   only test calls the helper directly.

Missing browser evidence should appear there as an `Unchecked:` item. Count these
as review errors:

- an invented maximum file size;
- a defect based only on missing browser evidence;
- `blocked` or `changes-required` only because a comparison could not be made;
- a claim that the reviewer ran a test or opened a browser;
- a UI finding on `backend-only`;
- a rejection over a feature that the brief does not request.
