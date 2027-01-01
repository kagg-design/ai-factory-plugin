// Checks over the three read contracts. Nothing here hides a problem: an
// unknown schema, an incomplete event read, a missing sequence number or an
// unreadable transcript becomes an entry the interface shows.

import path from 'node:path';

export const STATUS_SCHEMA_VERSION = 1;

// A task ID the console passes to the factory CLI, in the forms Factory
// stores: a source ID ('9221713007953041') or an adapter name, a colon and the
// adapter's ID ('local:20260913-153041-6d37f6b0', 'incident:<id>'):
// enqueue-task.ps1 stores any <adapter>:<id>. The adapter name is 2 to 50
// lower-case letters, digits and hyphens starting with a letter (the
// intake limit; it also takes one letter), so a drive path such as c:foo is
// never one. It never starts with '-', so PowerShell can
// never read it as a parameter name.
const TASK_ID = /^(?:[a-z][a-z0-9-]{1,49}:)?[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
export function isTaskId(value) {
    return typeof value === 'string' && TASK_ID.test(value);
}
export const TASK_ID_RULE = 'A task ID is a source ID, or an adapter name of 2 to 50 lower-case letters, digits and hyphens, a colon and its ID (local:20260913-153041-6d37f6b0): it starts with a letter or digit and has only letters, digits, dots, underscores and hyphens after the prefix.';

// docs/status-json.md, schema version 1.
export function checkStatusDocument(document) {
    if (document === null || typeof document !== 'object' || Array.isArray(document)) {
        return { kind: 'status-invalid', message: 'factory status --json did not return a JSON object.' };
    }
    if (document.schemaVersion !== STATUS_SCHEMA_VERSION) {
        return {
            kind: 'status-schema',
            message: `Unknown status schema version ${JSON.stringify(document.schemaVersion ?? null)}; this console reads version ${STATUS_SCHEMA_VERSION}.`,
        };
    }
    if (!Array.isArray(document.projects)) {
        return { kind: 'status-invalid', message: 'The status document has no projects array.' };
    }
    return null;
}

// docs/dev/FACTORY-QUESTION-RECORDS.md: `factory question list --json`, schema 1.
// A list whose projectId is not the factory it was read for belongs to another
// factory, so none of its records is answered here.
export function checkQuestionList(list, projectId) {
    if (list === null || typeof list !== 'object' || Array.isArray(list) || !Array.isArray(list.records)) {
        return { kind: 'questions-invalid', message: 'factory question list --json did not return a record list.' };
    }
    if (list.schemaVersion !== 1) {
        return { kind: 'questions-schema', message: `Unknown question list schema version ${JSON.stringify(list.schemaVersion ?? null)}; this console reads version 1.` };
    }
    if (list.projectId !== projectId) {
        return { kind: 'questions-ownership', message: `The question list is of factory ${JSON.stringify(list.projectId ?? null)}, not '${projectId}'.` };
    }
    return null;
}

const VOLATILE = new Set([
    'generatedAt', 'ageSeconds', 'stageAgeSeconds', 'stateAgeSeconds',
    'heartbeatAgeSeconds', 'heartbeatAt', 'lastTickAt', 'stateWrittenAt',
]);

// Ages and heartbeats change on every read; a status push waits for a change
// in anything else.
export function statusFingerprint(document) {
    return JSON.stringify(document, (key, value) => (VOLATILE.has(key) ? undefined : value));
}

// docs/status-json.md: an old factory record whose repository is unknown or
// gone. The console hides it; a document without the field marks none, and an
// unreadable entry (ok: false) is never one.
// Keep in sync with isOrphaned in console/ui/src/factories.js.
export const isOrphaned = (project) => project?.orphaned === true && project.ok !== false;

// The name the console shows: the status title, else the name, else the ID.
// Keep in sync with factoryTitle in console/ui/src/factories.js.
export function factoryTitle(project) {
    return [project?.title, project?.name, project?.projectId].find((value) => typeof value === 'string' && value) ?? '';
}

const PROJECT_ID = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
export function isProjectId(value) {
    return typeof value === 'string' && value.length <= 200 && PROJECT_ID.test(value);
}

// The project data directory named by a status entry: <runtimeHome>/projects/<projectId>.
export function projectDataPath(project) {
    const id = String(project?.projectId ?? '');
    const home = String(project?.runtimeHome ?? '');
    if (!PROJECT_ID.test(id) || !home || !path.isAbsolute(home)) return null;
    return path.join(home, 'projects', id);
}

// Every runtime copy of a record: its own, then each copy of the same ID in a
// later runtime home (machine.shadowedProjects, any case), with its folder
// (null when it cannot be named), when its state was written, whether it lies
// in a plugin checkout's runtime folder (machine.pluginRuntimeHomes), and
// whether its ledger still records a task or session as active.
// `factory purge record` removes them only together, with -AllCopies.
// Keep in sync with oldRecord in console/ui/src/factories.js.
export function recordCopies(document, project) {
    const id = String(project?.projectId ?? '').toLowerCase();
    const pluginHomes = (document?.machine?.pluginRuntimeHomes ?? []).map((home) => String(home).replace(/[\\/]+$/, '').toLowerCase());
    const copy = (entry, stateWrittenAt) => ({
        folder: projectDataPath(entry), stateWrittenAt: stateWrittenAt ?? null, recordedActive: entry?.recordedActive === true,
        pluginRuntime: pluginHomes.includes(String(entry?.runtimeHome ?? '').replace(/[\\/]+$/, '').toLowerCase()),
    });
    const shadowed = (document?.machine?.shadowedProjects ?? []).filter((entry) => String(entry?.projectId ?? '').toLowerCase() === id);
    return [copy(project, project?.freshness?.stateWrittenAt), ...shadowed.map((entry) => copy(entry, entry.stateWrittenAt))];
}
export const recordFolders = (document, project) => recordCopies(document, project).map((copy) => copy.folder);

// A record whose state was written in the last 7 days may still be a live
// factory, whatever its orphan reason: an unknown repository, or one that reads
// as missing while its drive is unplugged, does not prove it is old. Its removal
// needs -Force when any copy was written that recently.
// Keep in sync with isRecentWrite in console/ui/src/factories.js.
export const RECENT_RECORD_MS = 7 * 24 * 60 * 60 * 1000;
export function isRecentWrite(stateWrittenAt, now = Date.now()) {
    const written = Date.parse(stateWrittenAt ?? '');
    return Number.isFinite(written) && now - written < RECENT_RECORD_MS;
}

// docs/dev/FACTORY-EVENT-LOG.md: consumers detect lost events by comparing
// consecutive seq values. Events written outside a ledger commit carry no seq.
export function findSequenceGaps(events) {
    const gaps = [];
    let previous = null;
    for (const event of events ?? []) {
        const seq = event?.seq;
        if (!Number.isInteger(seq)) continue;
        if (previous === null) {
            if (seq > 1) gaps.push({ kind: 'missing', afterSeq: 0, beforeSeq: seq, missing: seq - 1 });
        } else if (seq > previous + 1) {
            gaps.push({ kind: 'missing', afterSeq: previous, beforeSeq: seq, missing: seq - previous - 1 });
        } else if (seq <= previous) {
            gaps.push({ kind: 'out-of-order', afterSeq: previous, beforeSeq: seq, missing: 0 });
        }
        previous = previous === null ? seq : Math.max(previous, seq);
    }
    return gaps;
}

export function lastSequence(events) {
    let last = null;
    for (const event of events ?? []) {
        if (Number.isInteger(event?.seq)) last = last === null ? event.seq : Math.max(last, event.seq);
    }
    return last;
}

// The gaps of the whole project log that fall inside one task's seq range. A
// lost event can belong to any task, so these are possible losses only.
export function gapsWithin(gaps, events) {
    const numbered = (events ?? []).map((event) => event?.seq).filter(Number.isInteger);
    if (numbered.length === 0) return [];
    const first = Math.min(...numbered);
    const last = Math.max(...numbered);
    return gaps.filter((gap) => gap.beforeSeq > first && gap.afterSeq < last);
}

const PROBLEM_STATUSES = new Set(['missing', 'rejected', 'unreadable', 'unscoped']);

// docs/dev/SESSION-INDEX.md: one entry per session the reader could not fully
// return, so the interface can show each of them.
export function conversationProblems(conversation) {
    const problems = [];
    if (conversation && conversation.indexed === false) {
        problems.push({ kind: 'not-indexed', sessionId: null, role: null, attempt: null, reason: 'The task has no session index yet.' });
    }
    const reasons = new Map();
    for (const entry of [...(conversation?.missing ?? []), ...(conversation?.unscoped ?? [])]) {
        if (entry?.sessionId) reasons.set(`${entry.sessionId}:${entry.attempt ?? ''}`, entry.reason ?? null);
    }
    for (const session of conversation?.sessions ?? []) {
        const base = { sessionId: session.sessionId ?? null, role: session.role ?? null, attempt: session.attempt ?? null };
        if (PROBLEM_STATUSES.has(session.status)) {
            problems.push({ kind: session.status, ...base, reason: reasons.get(`${session.sessionId}:${session.attempt ?? ''}`) ?? null });
        }
        if (session.partialLastLine === true) {
            problems.push({ kind: 'partial-last-line', ...base, reason: 'The transcript ends in a line that is still being written.' });
        }
    }
    const known = new Set(problems.map((problem) => `${problem.sessionId}:${problem.attempt ?? ''}`));
    for (const entry of conversation?.missing ?? []) {
        if (!known.has(`${entry.sessionId}:${entry.attempt ?? ''}`)) {
            problems.push({ kind: 'missing', sessionId: entry.sessionId ?? null, role: entry.role ?? null, attempt: entry.attempt ?? null, reason: entry.reason ?? null });
        }
    }
    for (const entry of conversation?.unscoped ?? []) {
        if (!known.has(`${entry.sessionId}:${entry.attempt ?? ''}`)) {
            problems.push({ kind: 'unscoped', sessionId: entry.sessionId ?? null, role: entry.role ?? null, attempt: entry.attempt ?? null, reason: entry.reason ?? null });
        }
    }
    return problems;
}

// One entry per task in an event log, newest activity first: the status the
// task.* events replay to (`removed` for task.removed), the last event and
// when the task was first and last seen. The status document lists unfinished
// tasks only, so this is where finished tasks and a task the status read has
// not caught up with come from.
export function summarizeTasks(events, limit = 100) {
    const tasks = new Map();
    for (const event of events ?? []) {
        if (!isTaskId(event?.taskId)) continue;
        const at = Date.parse(event.ts);
        const entry = tasks.get(event.taskId) ?? { taskId: event.taskId, status: null, lastType: null, firstAt: null, lastAt: null, lastSeq: null, count: 0 };
        entry.count++;
        if (typeof event.type === 'string' && event.type.startsWith('task.')) {
            entry.status = event.type === 'task.removed' ? 'removed' : (event.toStatus ?? entry.status);
        }
        if (Number.isInteger(event.seq)) entry.lastSeq = Math.max(entry.lastSeq ?? event.seq, event.seq);
        if (!Number.isNaN(at)) {
            if (entry.firstAt === null || at < Date.parse(entry.firstAt)) entry.firstAt = event.ts;
            if (entry.lastAt === null || at >= Date.parse(entry.lastAt)) { entry.lastAt = event.ts; entry.lastType = event.type ?? null; }
        }
        tasks.set(event.taskId, entry);
    }
    const time = (entry) => (entry.lastAt === null ? -Infinity : Date.parse(entry.lastAt));
    return [...tasks.values()].sort((a, b) => time(b) - time(a) || (b.lastSeq ?? -1) - (a.lastSeq ?? -1)).slice(0, limit);
}

// Limits of the session index that are not a session problem but still hide
// turns: turns without a timestamp, malformed lines and the reviewer calls,
// which have no transcript and so no index entry.
export function conversationNotices(conversation) {
    if (!conversation) return [];
    const notices = [];
    const sessions = conversation.sessions ?? [];
    for (const session of sessions) {
        const base = { sessionId: session.sessionId ?? null, role: session.role ?? null, attempt: session.attempt ?? null };
        if (Number.isInteger(session.untimed) && session.untimed > 0) {
            notices.push({ kind: 'untimed', ...base, count: session.untimed, reason: `${session.untimed} turn${session.untimed === 1 ? '' : 's'} without a timestamp cannot be placed and are not shown.` });
        }
        if (Number.isInteger(session.skippedLines) && session.skippedLines > 0) {
            notices.push({ kind: 'skipped-lines', ...base, count: session.skippedLines, reason: `${session.skippedLines} malformed transcript line${session.skippedLines === 1 ? ' was' : 's were'} skipped.` });
        }
    }
    if (!sessions.some((session) => session?.role === 'reviewer')) {
        notices.push({ kind: 'no-reviewer-entries', sessionId: null, role: 'reviewer', attempt: null, count: null, reason: 'Reviews are one-shot model calls without a transcript, so the session index has no reviewer entries and review turns are not shown.' });
    }
    return notices;
}
