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

// The count the status document reports, and its items by type in a fixed order;
// a type the console does not know keeps its own name, after the known ones.
export function operatorWaiting(project) {
    const items = Array.isArray(project?.operatorItems) ? project.operatorItems : [];
    const counts = new Map();
    for (const item of items) {
        const type = String(item?.type ?? 'other');
        counts.set(type, (counts.get(type) ?? 0) + 1);
    }
    const known = OPERATOR_TYPES.map(([type]) => type);
    const order = [...known.filter((type) => counts.has(type)), ...[...counts.keys()].filter((type) => !TYPE_LABELS.has(type)).sort()];
    return {
        total: Number.isInteger(project?.counts?.operatorItems) ? project.counts.operatorItems : items.length,
        byType: order.map((type) => ({ type, label: TYPE_LABELS.get(type) ?? type, count: counts.get(type) })),
    };
}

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
        waitsFor: item ? { type: item.type, label: item.label ?? TYPE_LABELS.get(item.type) ?? item.type, reason: item.reason ?? null, since: item.since ?? null } : null,
        action: action ? { type: action.type, reason: action.reason ?? null, since: action.since ?? null } : null,
        reason: task.reason ?? null, createdAt: task.createdAt ?? null, changedAt: task.updatedAt ?? null, source: 'status', replayed: null,
    };
}

function fromEvents(entry) {
    return {
        taskId: entry.taskId, title: null, status: entry.status, stage: entry.status, label: null, stateText: null,
        waitingOn: null, owner: null, waitsFor: null, action: null, reason: null, createdAt: entry.firstAt, changedAt: entry.lastAt,
        source: 'events', replayed: entry.status,
    };
}

function placeStatusTask(task) {
    if (task.owner === 'operator') return 'waiting';
    if (task.status === 'failed') return 'finished';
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
// waiting on an AI action or CI (with its reason), queued, parked and the recent
// finished ones (done, removed, failed), newest first.
// A task event newer than the status document wins over it: a task the status read
// has not caught up with is shown from its events, and a task finished since then
// moves to the finished group.
export function groupTasks(project, history = [], { finishedLimit = 10, statusAt = project?.generatedAt ?? null } = {}) {
    const groups = { running: [], waiting: [], ai: [], queued: [], parked: [], finished: [] };
    if (!project?.ok) return groups;
    const statusTime = time(statusAt);
    const summaries = new Map((history ?? []).filter((entry) => entry?.taskId).map((entry) => [entry.taskId, entry]));
    const newer = (entry) => entry && statusTime !== null && time(entry.lastAt) !== null && time(entry.lastAt) > statusTime;
    const listed = new Set();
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
        const task = fromEvents(summary);
        const group = placeEventTask(task);
        // Only the status document knows the unfinished tasks; an older event of a task it
        // does not list belongs to a task that left the ledger without a recorded event.
        if (group !== 'finished' && !newer(summary)) continue;
        groups[group].push(task);
    }
    groups.finished.sort((a, b) => (time(b.changedAt) ?? -Infinity) - (time(a.changedAt) ?? -Infinity));
    // The limit cuts the event log's history only: a task the status document still
    // lists is unfinished in the ledger ("Unfinished" counts it) and always stays.
    let kept = 0;
    groups.finished = groups.finished.filter((task) => task.source === 'status' || kept++ < finishedLimit);
    return groups;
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
