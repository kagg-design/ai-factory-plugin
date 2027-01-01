// The factory screen's task groups and the operator's waiting items, from the
// status document (docs/status-json.md) and the event log task summaries of
// /api/factories/<id>. Plain functions without React, so the Node tests use them too.

const OPERATOR_TYPES = [
    ['question', 'Questions'], ['review', 'Review'], ['go', 'GO'], ['my-call', 'MY CALL'],
    ['blocked', 'Blocked'], ['failed', 'Failed'], ['merge-gate', 'Merge gate'], ['handoff', 'Handoff'],
];
const TYPE_LABELS = new Map(OPERATOR_TYPES);
const FINISHED = new Set(['done', 'removed']);
const PARKED = new Set(['held', 'rejected']);
// Owners that act next without the operator: an AI action, or CI (docs/status-json.md).
const AI_OWNERS = new Set(['orchestrator', 'ci']);
// Orchestrator items that only close out a done task (docs/status-json.md).
const CLOSING = new Map([['production-report', 'report pending'], ['source-completion', 'source completion pending']]);

// The label of an operator item type; a type the console does not know keeps its name.
export const operatorTypeLabel = (type) => TYPE_LABELS.get(type) ?? String(type ?? 'other');

// What waits on the operator: total is the number of rows the factory screen's
// "Waiting for you" section shows (a task, or an item without a listed task),
// and those same rows by what each waits for, in a fixed order; a type the console does not know
// keeps its own name, after the known ones.
export function operatorWaiting(project) {
    // The badges count the same rows as the total: one per row, by what it waits for.
    const rows = groupTasks(project).waiting;
    const counts = new Map();
    for (const row of rows) {
        const type = String(row.waitsFor?.type ?? row.waitingOn ?? 'other');
        counts.set(type, (counts.get(type) ?? 0) + 1);
    }
    const known = OPERATOR_TYPES.map(([type]) => type);
    const order = [...known.filter((type) => counts.has(type)), ...[...counts.keys()].filter((type) => !TYPE_LABELS.has(type)).sort()];
    return {
        total: rows.length,
        byType: order.map((type) => ({ type, label: TYPE_LABELS.get(type) ?? type, count: counts.get(type) })),
    };
}

// What waits on the orchestrator or CI: the rows of the factory screen's
// "In progress: AI action or CI" section, one per task or item without a task.
export const aiWaiting = (project) => groupTasks(project).ai.length;

const time = (value) => {
    const parsed = Date.parse(value ?? '');
    return Number.isNaN(parsed) ? null : parsed;
};

function fromStatus(task, project) {
    const item = (project.operatorItems ?? []).find((entry) => entry?.taskId === task.taskId) ?? null;
    const action = (project.orchestratorItems ?? []).find((entry) => entry?.taskId === task.taskId) ?? null;
    return {
        taskId: task.taskId, title: task.title ?? null, status: task.status ?? null, stage: task.stage ?? null,
        label: task.label ?? null, stateText: task.stateText ?? null, waitingOn: task.waitingOn ?? null, owner: task.owner ?? null,
        waitsFor: item ? { type: item.type, label: item.label ?? TYPE_LABELS.get(item.type) ?? item.type, reason: item.reason ?? null, since: item.since ?? null, command: item.command ?? null } : null,
        action: action ? { type: action.type, reason: action.reason ?? null, since: action.since ?? null, command: action.command ?? null } : null,
        reason: task.reason ?? null, nextAction: task.nextAction ?? null, createdAt: task.createdAt ?? null, changedAt: task.updatedAt ?? null, source: 'status', replayed: null,
    };
}

// A task from the event log; a finished one is named by the status document's finished list.
function fromEvents(entry, finished = null) {
    return {
        taskId: entry.taskId, title: finished?.title || null, status: entry.status, stage: entry.status, label: null, stateText: null,
        waitingOn: null, owner: null, waitsFor: null, action: null, reason: null, createdAt: entry.firstAt, changedAt: entry.lastAt,
        source: 'events', replayed: entry.status,
    };
}

// A finished task of the status document that the event log read does not name.
function fromFinished(entry) {
    return {
        taskId: entry.taskId, title: entry.title || null, status: entry.status === 'rejected' ? 'rejected' : 'done', stage: null, label: null, stateText: null,
        waitingOn: null, owner: null, waitsFor: null, action: null, reason: null, createdAt: null, changedAt: entry.finishedAt ?? null,
        source: 'finished', replayed: null,
    };
}

// An operator or orchestrator item whose task its section does not list (a
// factory item without a task, or a task listed in another section or no longer).
function fromItem(item, index, owner = 'operator') {
    const waits = { type: item.type, label: item.label ?? operatorTypeLabel(item.type), reason: item.reason ?? null, since: item.since ?? null, command: item.command ?? null };
    return {
        key: `${owner === 'operator' ? 'item' : 'ai'}:${index}`, taskId: typeof item.taskId === 'string' && item.taskId ? item.taskId : null, title: item.title || null, status: null,
        stage: item.stage ?? null, label: item.label ?? null, stateText: null, waitingOn: item.type ?? null, owner,
        waitsFor: owner === 'operator' ? waits : null, action: owner === 'operator' ? null : waits,
        command: item.command ?? null, reason: null, nextAction: null, createdAt: null, changedAt: item.since ?? null, source: 'item', replayed: null,
    };
}

// Why a failed task failed and what settles it, from what the status document says of it.
export function failureOf(task) {
    const reason = task?.reason ?? task?.action?.reason ?? task?.waitsFor?.reason ?? task?.stateText ?? null;
    const command = task?.nextAction ?? task?.action?.command ?? task?.waitsFor?.command ?? (task?.taskId ? `factory inspect ${task.taskId}` : null);
    return { reason, command };
}

function placeStatusTask(task) {
    if (task.owner === 'operator') return 'waiting';
    if (task.status === 'failed') return 'failed';
    if (task.status === 'queued') return 'queued';
    if (PARKED.has(task.waitingOn) || PARKED.has(task.status)) return 'parked';
    if (AI_OWNERS.has(task.owner)) return 'ai';
    return 'running';
}

function placeEventTask(task) {
    if (FINISHED.has(task.status) || task.status === 'failed') return 'finished';
    if (task.status === 'queued') return 'queued';
    if (PARKED.has(task.status)) return 'parked';
    return 'running';
}

// Groups for the factory screen: running (with stage), waiting for the operator,
// waiting on an AI action or CI (with its reason and command), done tasks whose
// production report or source completion is pending, the failed tasks
// the ledger still holds (with why and what to do), queued, parked and the
// recent finished ones (done, removed, and failed ones the event log alone names), newest first.
// A task event newer than the status document wins over it: a task the status read
// has not caught up with is shown from its events, and a task finished since then
// moves to the finished group.
export function groupTasks(project, history = [], { finishedLimit = 10, statusAt = project?.generatedAt ?? null } = {}) {
    const groups = { running: [], waiting: [], ai: [], closing: [], failed: [], queued: [], parked: [], finished: [] };
    if (!project?.ok) return groups;
    const statusTime = time(statusAt);
    const summaries = new Map((history ?? []).filter((entry) => entry?.taskId).map((entry) => [entry.taskId, entry]));
    const newer = (entry) => entry && statusTime !== null && time(entry.lastAt) !== null && time(entry.lastAt) > statusTime;
    const finishedList = new Map((Array.isArray(project.finishedTasks) ? project.finishedTasks : []).filter((entry) => entry?.taskId).map((entry) => [entry.taskId, entry]));
    const listed = new Set();
    const unfinished = new Set((project.tasks ?? []).map((task) => task?.taskId));
    for (const raw of project.tasks ?? []) {
        if (!raw?.taskId) continue;
        listed.add(raw.taskId);
        const task = fromStatus(raw, project);
        const summary = summaries.get(raw.taskId);
        if (newer(summary) && summary.status && summary.status !== task.status) {
            task.replayed = summary.status;
            task.changedAt = summary.lastAt;
            if (FINISHED.has(summary.status)) { task.status = summary.status; groups.finished.push(task); continue; }
        }
        groups[placeStatusTask(task)].push(task);
    }
    for (const summary of summaries.values()) {
        if (listed.has(summary.taskId) || !summary.status) continue;
        const task = fromEvents(summary, finishedList.get(summary.taskId));
        const group = placeEventTask(task);
        // Only the status document knows the unfinished tasks; an older event of a task it
        // does not list belongs to a task that left the ledger without a recorded event.
        if (group !== 'finished' && !newer(summary)) continue;
        groups[group].push(task);
        listed.add(summary.taskId);
    }
    for (const entry of finishedList.values()) {
        if (!listed.has(entry.taskId)) groups.finished.push(fromFinished(entry));
    }
    // Every operator item has a row: one whose task is not waiting gets its own.
    const waitingIds = new Set(groups.waiting.map((task) => task.taskId));
    (project.operatorItems ?? []).forEach((item, index) => {
        if (!item || typeof item !== 'object') return;
        const row = fromItem(item, index);
        if (row.taskId !== null && waitingIds.has(row.taskId)) return;
        if (row.taskId !== null) waitingIds.add(row.taskId);
        groups.waiting.push(row);
    });
    // Every orchestrator item too: one whose task waits on the operator or is
    // not an AI task (a failed task, say) gets its own row here as well. A done
    // task that only waits for its report is not in progress: it has its own group.
    const aiIds = new Set(groups.ai.map((task) => task.taskId));
    (project.orchestratorItems ?? []).forEach((item, index) => {
        if (!item || typeof item !== 'object') return;
        const row = fromItem(item, index, 'orchestrator');
        if (row.taskId !== null && aiIds.has(row.taskId)) return;
        if (row.taskId !== null) {
            aiIds.add(row.taskId);
            const listedTask = [...groups.failed, ...groups.running, ...groups.queued, ...groups.parked, ...groups.waiting].find((task) => task.taskId === row.taskId);
            if (listedTask) Object.assign(row, { title: listedTask.title ?? row.title, status: listedTask.status, stage: listedTask.stage ?? row.stage, createdAt: listedTask.createdAt });
        }
        const closing = row.taskId !== null && !unfinished.has(row.taskId) && CLOSING.get(item.type);
        if (closing) row.label = closing;
        groups[closing ? 'closing' : 'ai'].push(row);
    });
    groups.finished.sort((a, b) => (time(b.changedAt) ?? -Infinity) - (time(a.changedAt) ?? -Infinity));
    // The limit cuts the event log's history only: a task the status document still
    // lists is unfinished in the ledger ("Unfinished" counts it) and always stays.
    let kept = 0;
    groups.finished = groups.finished.filter((task) => task.source === 'status' || kept++ < finishedLimit);
    return groups;
}

// The rows of a task's details panel: what the status document says of the
// task, then what `factory inspect` adds (/api/.../tasks/<id>/details). A
// field neither knows is left out.
export function taskDetailRows(task, details = null) {
    const state = details?.state ?? ([task?.stateText, task?.status && `(${task.status})`].filter(Boolean).join(' ') || null);
    const reason = task?.waitsFor?.reason ?? task?.action?.reason ?? task?.reason ?? details?.reason ?? null;
    const review = details?.reviewFailed ? `failed: ${details.reviewFailed}` : details?.review ?? null;
    return [
        ['State', state], ['Reason', reason], ['Next', task?.nextAction ?? task?.command ?? null],
        ['Commit', details?.commit ?? null], ['Branch', details?.branch ?? null], ['Worktree', details?.worktree ?? null],
        ['Review', review], ['Review summary', details?.reviewSummary ?? null],
    ].filter(([, value]) => value);
}

// "45 s", "12 min", "3 h 5 min", "2 d 4 h"; null for an unknown time.
export function formatAge(seconds) {
    if (!Number.isFinite(seconds) || seconds < 0) return null;
    const s = Math.floor(seconds);
    if (s < 60) return `${s} s`;
    const minutes = Math.floor(s / 60);
    if (minutes < 60) return `${minutes} min`;
    const hours = Math.floor(minutes / 60);
    if (hours < 24) return minutes % 60 ? `${hours} h ${minutes % 60} min` : `${hours} h`;
    const days = Math.floor(hours / 24);
    return hours % 24 ? `${days} d ${hours % 24} h` : `${days} d`;
}

export function ageSince(value, now = Date.now()) {
    const at = time(value);
    return at === null ? null : formatAge(Math.max(0, (now - at) / 1000));
}

// A time in the reader's local time, as the other screens show it; the text itself when it is no time.
export function localDateTime(value) {
    const at = time(value);
    return at === null ? String(value ?? '') : new Date(at).toLocaleString([], { dateStyle: 'medium', timeStyle: 'medium' });
}

// An event type as words: 'task.baseline' is "Task baseline", 'worker-session.started' "Worker session started".
export function eventLabel(type) {
    const words = String(type ?? '').replace(/[._-]+/g, ' ').trim();
    return words ? words[0].toUpperCase() + words.slice(1) : 'Event';
}

// The scheduler badge and phrase. A dead scheduler with nothing runnable keeps
// its phrase, but its badge says nothing waits on it; red stays for a dead one with work.
export function schedulerView(project) {
    const scheduler = project?.scheduler ?? null;
    const health = scheduler?.health ?? null;
    const idle = health === 'dead' && scheduler.actionRequired !== true && !(Number(project?.counts?.nativeRunnable) > 0);
    return { status: idle ? 'stopped' : health, label: idle ? 'stopped, nothing to do' : health, summary: scheduler?.summary ?? null };
}
