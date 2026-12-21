// How the interface names factories and which ones it shows, from the status
// document (docs/status-json.md). Plain functions without React, so the Node
// tests use them too.

import { operatorWaiting } from './tasks.js';

const DOT = ' \u00B7 ';

// An old factory record whose repository is unknown or gone. A document
// without the field (an older plugin) marks none, and an unreadable entry
// (ok: false) is never one.
// Keep in sync with isOrphaned in console/server/contracts.js.
export const isOrphaned = (project) => project?.orphaned === true && project.ok !== false;

// The status title, else the folder name, else the ID. URLs keep the ID.
// Keep in sync with factoryTitle in console/server/contracts.js.
export function factoryTitle(project) {
    return [project?.title, project?.name, project?.projectId].find((value) => typeof value === 'string' && value) ?? '';
}

// The folder name beside the title when the title alone does not say which
// factory it is ("Payments · billing-service"); null when they read the same.
export function factorySubtitle(project) {
    const name = typeof project?.name === 'string' ? project.name : '';
    return name && name.toLowerCase() !== factoryTitle(project).toLowerCase() ? name : null;
}

// The overview: the factories it shows, the machine figures over them, and the
// old records it leaves out, so they stay discoverable (read-only). With no old
// record the figures are the document's own machine counts.
export function overview(document) {
    const listed = (document?.projects ?? []).filter(Boolean);
    const projects = listed.filter((project) => !isOrphaned(project));
    const hiddenRecords = listed.filter(isOrphaned).map((project) => ({
        projectId: project.projectId, title: factoryTitle(project), orphanReason: project.orphanReason ?? null,
    }));
    const readable = projects.filter((project) => project.ok);
    const sum = (value) => readable.reduce((total, project) => total + (Number(value(project)) || 0), 0);
    return {
        projects,
        hidden: hiddenRecords.length,
        hiddenRecords,
        machine: document?.machine ? {
            projectCount: projects.length,
            runningCount: readable.filter((project) => project.state === 'running').length,
            activeWorkers: sum((project) => project.capacity?.activeWorkers),
            operatorItems: sum((project) => operatorWaiting(project).total),
        } : null,
    };
}

// Why a record counts as old, in a few words.
export function orphanReasonText(reason) {
    return reason === 'repository-missing' ? 'repository folder no longer exists' : 'repository cannot be determined';
}

// What #/factory/<id> and its task screens show instead of a factory screen for an old record.
export function orphanNotice(project) {
    if (!isOrphaned(project)) return null;
    const why = project.orphanReason === 'repository-missing'
        ? `Its repository folder no longer exists${project.repositoryPath ? `: ${project.repositoryPath}` : ''}.`
        : 'Its repository cannot be determined.';
    return {
        title: 'Old factory record',
        text: `${project.projectId} is an old factory record without a repository, not a live factory. ${why} The console leaves it out of the overview, the inbox and the metrics.`,
    };
}

// The browser tab title of a screen, by route name and parameters.
export function pageTitle(route, params = {}, document = null) {
    const project = params.projectId ? (document?.projects ?? []).find((entry) => entry?.projectId === params.projectId) ?? null : null;
    const factory = project ? factoryTitle(project) : params.projectId ?? null;
    const task = params.taskId ? (project?.tasks ?? []).find((entry) => entry?.taskId === params.taskId)?.title ?? params.taskId : null;
    const parts = {
        factory: [factory], 'metrics-factory': ['Metrics', factory], metrics: ['Metrics'],
        inbox: ['Inbox'], conversation: [task, factory], pair: ['Pair'],
    }[route] ?? [];
    return [...parts.filter(Boolean), 'Factory console'].join(DOT);
}
