// The inbox: every open question record and every GO or MY CALL decision of
// the factories in the status document, but for old factory records without a
// repository, grouped by task, newest first. Pure
// functions over what the read model already holds; nothing here reads.

import { decisionVersion, isDecisionTask, isRecordId } from './answers.js';
import { factoryTitle, isOrphaned } from './contracts.js';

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
        const group = (taskId) => {
            const key = `${project.projectId}/${taskId}`;
            if (!groups.has(key)) {
                const task = tasks.get(taskId);
                groups.set(key, { key, projectId: project.projectId, factory, factoryName, taskId,
                    title: task?.title ?? null, stage: task?.stage ?? null, label: task?.label ?? null, records: [], decision: null });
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
    }
    const newest = (entry) => Math.max(0, ...entry.records.map((record) => time(record.updatedAt ?? record.createdAt)), time(entry.decision?.since));
    const list = [...groups.values()];
    for (const entry of list) {
        entry.records.sort((a, b) => time(b.updatedAt ?? b.createdAt) - time(a.updatedAt ?? a.createdAt));
        entry.newestAt = new Date(newest(entry)).toISOString();
    }
    list.sort((a, b) => newest(b) - newest(a) || a.key.localeCompare(b.key));
    return {
        groups: list, problems,
        counts: {
            records: list.reduce((sum, entry) => sum + entry.records.length, 0),
            questions: list.reduce((sum, entry) => sum + entry.records.reduce((inner, record) => inner + record.questions.length, 0), 0),
            decisions: list.filter((entry) => entry.decision).length,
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

// `factory inspect` prints one tree entry per field, wrapped at 120 columns.
export function parseInspectDetails(text) {
    const entries = [];
    for (const line of String(text ?? '').split(/\r?\n/)) {
        const start = /^[\u251C\u2514\u2570\u256D]\u2500 (.*)$/.exec(line);
        const more = /^\u2502 {2}(.*)$/.exec(line);
        if (start) entries.push(start[1].trim());
        else if (more && entries.length) entries[entries.length - 1] += ` ${more[1].trim()}`;
    }
    const details = { planSummary: null, planApproach: null, review: null, reviewSummary: null, myCall: null, risks: [], rollback: [] };
    for (const entry of entries) {
        const field = DETAIL_FIELDS.find(([prefix]) => entry.startsWith(prefix));
        if (!field) continue;
        const value = entry.slice(field[0].length).trim();
        if (Array.isArray(details[field[1]])) details[field[1]].push(value);
        else details[field[1]] ??= value;
    }
    return details;
}
