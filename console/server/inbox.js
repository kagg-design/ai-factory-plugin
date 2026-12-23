// The inbox: every open question record, every GO or MY CALL decision and
// every other operator item of the factories in the status document, but for
// old factory records without a repository, grouped by task (a factory's item
// without a task is a group of its own), newest first. Its counts are exactly
// what it lists. Pure functions over what the read model already holds;
// nothing here reads.

import { decisionVersion, isDecisionTask, isRecordId } from './answers.js';
import { factoryTitle, isOrphaned, isTaskId } from './contracts.js';

const time = (value) => {
    const parsed = Date.parse(value ?? '');
    return Number.isNaN(parsed) ? 0 : parsed;
};

const pick = (source, names) => Object.fromEntries(names.filter((name) => source?.[name] !== undefined).map((name) => [name, source[name]]));

function inboxQuestion(question) {
    return pick(question, ['number', 'id', 'text', 'proposedAnswer', 'answeredBefore', 'previousAnswer', 'rockId', 'rockQuestionId', 'rockQuestionIds']);
}

function inboxRecord(record) {
    return {
        ...pick(record, ['id', 'projectId', 'taskId', 'storyGid', 'attempt', 'sessionId', 'source', 'context', 'createdAt', 'updatedAt', 'answerable', 'blocker']),
        requiresHuman: record.requiresHuman === true,
        version: String(record.updatedAt ?? ''),
        questions: (record.questions ?? []).map(inboxQuestion).sort((a, b) => (a.number ?? 0) - (b.number ?? 0)),
    };
}

function inboxDecision(project, task) {
    const item = (project.operatorItems ?? []).find((entry) => entry?.taskId === task.taskId && (entry.type === 'go' || entry.type === 'my-call')) ?? null;
    return {
        kind: task.waitingOn, label: task.label ?? null, stage: task.stage ?? null, owner: task.owner ?? null,
        stateText: task.stateText ?? null, reason: item?.reason ?? task.reason ?? null, command: item?.command ?? task.nextAction ?? null,
        since: item?.since ?? task.updatedAt ?? null, updatedAt: task.updatedAt ?? null, version: decisionVersion(task),
        // Both go through existing commands: factory go and factory reject -Keep.
        actions: project.repositoryPath ? ['go', 'reject'] : [],
    };
}

// An operator item the inbox shows as it is: what it waits on, why and the command that settles it.
function inboxAttention(item) {
    return { type: String(item.type ?? 'other'), kind: item.kind ?? null, title: item.title || null, stage: item.stage ?? null, label: item.label ?? null,
        reason: item.reason ?? null, command: item.command ?? null, since: item.since ?? null };
}

// reads: Map projectId -> { records, error } from `factory question list --json`.
export function buildInbox(document, reads = new Map()) {
    const groups = new Map();
    const problems = [];
    const seen = new Set();
    for (const project of document?.projects ?? []) {
        // An old factory record without a repository asks nothing of the operator.
        if (!project?.ok || typeof project.projectId !== 'string' || isOrphaned(project)) continue;
        const factory = factoryTitle(project);
        // The folder name, shown small beside the title when the two differ.
        const factoryName = typeof project.name === 'string' && project.name ? project.name : null;
        const tasks = new Map((project.tasks ?? []).map((task) => [task?.taskId, task]));
        // taskId null: the factory's own items, keyed '<projectId>/'.
        const group = (taskId, title = null) => {
            const key = `${project.projectId}/${taskId ?? ''}`;
            if (!groups.has(key)) {
                const task = tasks.get(taskId);
                groups.set(key, { key, projectId: project.projectId, factory, factoryName, taskId,
                    title: task?.title ?? title ?? null, stage: task?.stage ?? null, label: task?.label ?? null, records: [], decision: null, attention: [] });
            }
            return groups.get(key);
        };
        const read = reads.get(project.projectId);
        if (!project.repositoryPath) problems.push({ projectId: project.projectId, factory, factoryName, kind: 'repository-unresolved', message: 'The factory has no known repository path; its questions cannot be read.' });
        else if (read?.error) problems.push({ projectId: project.projectId, factory, factoryName, ...read.error });
        for (const record of read?.records ?? []) {
            // A record of another factory is never shown here: it is answered where it belongs.
            if (record?.status !== 'open' || !isRecordId(record.id) || record.projectId !== project.projectId) continue;
            const key = `${project.projectId}/${record.id}`;
            if (seen.has(key)) continue;
            seen.add(key);
            group(record.taskId).records.push(inboxRecord(record));
        }
        for (const task of project.tasks ?? []) {
            if (isDecisionTask(task)) group(task.taskId).decision = inboxDecision(project, task);
        }
        // Every other operator item, so each one the status counts is shown:
        // a GO or MY CALL item is its decision, a question item its open records.
        for (const item of project.operatorItems ?? []) {
            if (!item || typeof item !== 'object') continue;
            const taskId = isTaskId(item.taskId) ? item.taskId : null;
            const shown = taskId === null ? null : groups.get(`${project.projectId}/${taskId}`);
            if ((item.type === 'go' || item.type === 'my-call') && shown?.decision) continue;
            if (item.type === 'question' && shown?.records.length) continue;
            group(taskId, item.title || null).attention.push(inboxAttention(item));
        }
    }
    const newest = (entry) => Math.max(0, ...entry.records.map((record) => time(record.updatedAt ?? record.createdAt)), time(entry.decision?.since),
        ...entry.attention.map((item) => time(item.since)));
    const list = [...groups.values()];
    for (const entry of list) {
        entry.records.sort((a, b) => time(b.updatedAt ?? b.createdAt) - time(a.updatedAt ?? a.createdAt));
        entry.newestAt = new Date(newest(entry)).toISOString();
    }
    list.sort((a, b) => newest(b) - newest(a) || a.key.localeCompare(b.key));
    const records = list.reduce((sum, entry) => sum + entry.records.length, 0);
    const decisions = list.filter((entry) => entry.decision).length;
    const other = list.reduce((sum, entry) => sum + entry.attention.length, 0);
    return {
        groups: list, problems,
        // waiting: what the inbox lists, one per record, decision and other item.
        counts: {
            records, questions: list.reduce((sum, entry) => sum + entry.records.reduce((inner, record) => inner + record.questions.length, 0), 0),
            decisions, other, waiting: records + decisions + other,
        },
    };
}

// The conversation message where a record's question arose: the last message
// of its asking attempt (and session, when recorded) at or before the record
// was created. null when the conversation has none: the link then opens at
// the latest message.
export function questionAnchor(messages, record) {
    const asked = time(record?.createdAt);
    const ofAttempt = (messages ?? []).filter((message) => typeof message?.anchor === 'string' && message.attempt === record?.attempt &&
        (!record?.sessionId || message.sessionId === record.sessionId));
    const before = ofAttempt.filter((message) => asked && time(message.timestamp) && time(message.timestamp) <= asked);
    return (before.at(-1) ?? ofAttempt.at(-1))?.anchor ?? null;
}

const DETAIL_FIELDS = [
    ['Plan summary: ', 'planSummary'], ['Plan approach: ', 'planApproach'], ['Review: ', 'review'],
    ['Review summary: ', 'reviewSummary'], ['My Call: ', 'myCall'], ['Review risk: ', 'risks'], ['Rollback: ', 'rollback'],
];
// What a task's details panel shows besides its events.
const TASK_FIELDS = [
    ['State: ', 'state'], ['Reason: ', 'reason'], ['Branch: ', 'branch'], ['Commit: ', 'commit'], ['Worktree: ', 'worktree'],
    ['Review: ', 'review'], ['Review summary: ', 'reviewSummary'], ['Review failed: ', 'reviewFailed'],
];

// `factory inspect` prints one tree entry per field, wrapped at 120 columns.
function inspectEntries(text) {
    const entries = [];
    for (const line of String(text ?? '').split(/\r?\n/)) {
        const start = /^[\u251C\u2514\u2570\u256D]\u2500 (.*)$/.exec(line);
        const more = /^\u2502 {2}(.*)$/.exec(line);
        if (start) entries.push(start[1].trim());
        else if (more && entries.length) entries[entries.length - 1] += ` ${more[1].trim()}`;
    }
    return entries;
}

// State, reason, branch, commit, worktree and review verdict of any task; a field inspect does not print is null.
export function parseTaskDetails(text) {
    const details = Object.fromEntries(TASK_FIELDS.map(([, name]) => [name, null]));
    for (const entry of inspectEntries(text)) {
        const field = TASK_FIELDS.find(([prefix]) => entry.startsWith(prefix));
        if (field) details[field[1]] ??= entry.slice(field[0].length).trim();
    }
    return details;
}

export function parseInspectDetails(text) {
    const details = { planSummary: null, planApproach: null, review: null, reviewSummary: null, myCall: null, risks: [], rollback: [] };
    for (const entry of inspectEntries(text)) {
        const field = DETAIL_FIELDS.find(([prefix]) => entry.startsWith(prefix));
        if (!field) continue;
        const value = entry.slice(field[0].length).trim();
        if (Array.isArray(details[field[1]])) details[field[1]].push(value);
        else details[field[1]] ??= value;
    }
    return details;
}
