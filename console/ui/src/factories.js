// How the interface names factories and which ones it shows, from the status
// document (docs/status-json.md). Plain functions without React, so the Node
// tests use them too.

import { operatorWaiting, schedulerView } from './tasks.js';

const DOT = ' \u00B7 ';

// How much a factory needs a look, for the overview order: 0 when it waits on
// the operator or has a problem (unreadable, a failing or stale scheduler, a
// dead one with work), 1 with work in progress or AI actions, 2 when idle.
export function needRank(project) {
    if (!project?.ok) return 0;
    const health = schedulerView(project).status;
    if (operatorWaiting(project).total > 0 || ['dead', 'failing', 'stale'].includes(health) || project.scheduler?.actionRequired === true) return 0;
    const counts = project.counts ?? {};
    if (Number(project.capacity?.activeWorkers) > 0 || Number(counts.orchestratorItems) > 0 || Number(counts.unfinished) > 0) return 1;
    return 2;
}

// The overview order: by need, then by title, then by ID.
export function byNeed(a, b) {
    return needRank(a) - needRank(b) || factoryTitle(a).localeCompare(factoryTitle(b), undefined, { sensitivity: 'base' }) ||
        String(a?.projectId ?? '').localeCompare(String(b?.projectId ?? ''));
}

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

// The overview: the factories it shows, by need (byNeed), the machine figures
// over them, and the old records it leaves out, so they stay discoverable.
// With no old record the figures are the document's own machine counts.
export function overview(document) {
    const listed = (document?.projects ?? []).filter(Boolean);
    const projects = listed.filter((project) => !isOrphaned(project)).sort(byNeed);
    const shadowed = document?.machine?.shadowedProjects ?? [];
    const pluginHomes = document?.machine?.pluginRuntimeHomes ?? [];
    const hiddenRecords = listed.filter(isOrphaned).map((project) => oldRecord(project, shadowed, Date.now(), pluginHomes));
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

// The runtime folder of a status entry, as the console service names it:
// <runtimeHome>\projects\<projectId> (projectDataPath in console/server/contracts.js).
export function runtimeFolder(project) {
    const home = typeof project?.runtimeHome === 'string' ? project.runtimeHome.replace(/[\\/]+$/, '') : '';
    const id = String(project?.projectId ?? '');
    if (!home || !/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(id)) return null;
    const separator = home.includes('\\') || !home.includes('/') ? '\\' : '/';
    return [home, 'projects', id].join(separator);
}

// A state written in the last 7 days may belong to a live factory, whatever
// the orphan reason: an unknown repository, or one that reads as missing while
// its drive is unplugged, does not prove it is old. Removal then needs -Force.
// Keep in sync with isRecentWrite in console/server/contracts.js.
export function isRecentWrite(stateWrittenAt, now = Date.now()) {
    const written = Date.parse(stateWrittenAt ?? '');
    return Number.isFinite(written) && now - written < 7 * 24 * 60 * 60 * 1000;
}
export const isRecentRecord = (project, now = Date.now()) => isRecentWrite(project?.freshness?.stateWrittenAt, now);

const homeKey = (home) => String(home ?? '').replace(/[\\/]+$/, '').toLowerCase();

// What the overview lists of an old record so the operator can act on it:
// what it is, where it lives (every copy of its ID in another runtime home
// too, machine.shadowedProjects), which copies were written recently or lie in
// a plugin checkout's runtime folder (machine.pluginRuntimeHomes), whether any
// still records a task or session as active, and how to remove it in a terminal.
// Keep the copies in sync with recordCopies in console/server/contracts.js.
export function oldRecord(project, shadowed = [], now = Date.now(), pluginHomes = []) {
    const id = String(project.projectId ?? '').toLowerCase();
    const plugin = new Set(pluginHomes.map(homeKey));
    const entries = [{ entry: project, stateWrittenAt: project.freshness?.stateWrittenAt },
        ...shadowed.filter((copy) => String(copy?.projectId ?? '').toLowerCase() === id).map((copy) => ({ entry: copy, stateWrittenAt: copy.stateWrittenAt }))];
    const copies = entries.map(({ entry }) => runtimeFolder(entry));
    const recentCopies = entries.filter(({ stateWrittenAt }) => isRecentWrite(stateWrittenAt, now)).map(({ entry, stateWrittenAt }) => ({ folder: runtimeFolder(entry), stateWrittenAt }));
    const pluginRuntimeFolders = entries.filter(({ entry }) => plugin.has(homeKey(entry.runtimeHome))).map(({ entry }) => runtimeFolder(entry));
    const recentlyWritten = recentCopies.length > 0;
    const recordedActive = entries.some(({ entry }) => entry.recordedActive === true);
    const flags = `${copies.length > 1 ? ' -AllCopies' : ''}${recentlyWritten || recordedActive ? ' -Force' : ''}${pluginRuntimeFolders.length ? ' -IncludePluginRuntime' : ''}`;
    return {
        projectId: project.projectId, title: factoryTitle(project), orphanReason: project.orphanReason ?? null,
        repositoryPath: project.repositoryPath ?? null, runtimeHome: project.runtimeHome ?? null, folder: copies[0], copies,
        configRepo: project.configRepo ?? null, stateWrittenAt: project.freshness?.stateWrittenAt ?? null, recentlyWritten, recentCopies, pluginRuntimeFolders, recordedActive,
        preview: `factory purge record ${project.projectId}${copies.length > 1 ? ' -AllCopies' : ''}`, command: `factory purge record ${project.projectId}${flags} -Yes`,
    };
}

// Why a record goes only from PowerShell, instead of a Remove button. The ledger
// still records a task or session as active, and the console cannot tell that it
// ended. factory purge record refuses it even with -Force while a copy is recent.
export function recordedActiveNote(record) {
    if (!record.recordedActive) return null;
    const wait = record.recentlyWritten ? ' Its state was written within 7 days, so the command refuses it until the state is older.' : '';
    return `Remove from PowerShell only: a task or session of this record is still recorded as active. Check that no session still works on it, then run the command above with -Force.${wait}`;
}

// The confirmation of a removal: every folder that goes and, for a recent
// copy, when it was written and why that matters.
export function removalConfirmation(record, formatTime = (value) => value) {
    const lines = [`Remove the runtime folder${record.copies.length > 1 ? 's' : ''} of the old factory record ${record.projectId}?`, '', ...record.copies, ''];
    if (record.copies.length > 1) lines.push(`Its ID has ${record.copies.length} copies in different runtime homes; removing only one would bring the next back, so every copy is removed.`, '');
    for (const copy of record.recentCopies ?? []) {
        lines.push(`${record.copies.length > 1 ? `The copy ${copy.folder} was` : 'Its state was'} last written ${formatTime(copy.stateWrittenAt)}, within the last 7 days: it may still be a live factory, because an unknown repository, or one on an unplugged drive, does not prove it is old. Remove it only if you are sure it is old.`, '');
    }
    lines.push(`This deletes ${record.copies.length > 1 ? 'those folders' : 'that folder'} and everything in ${record.copies.length > 1 ? 'them' : 'it'}.`);
    return lines.join('\n');
}

// The second confirmation for copies in a plugin checkout's runtime folder,
// which the plugin's repository protects: it names each such folder. Null when
// the record has none.
export function pluginRuntimeConfirmation(record) {
    const folders = record.pluginRuntimeFolders ?? [];
    if (!folders.length) return null;
    return [`${folders.length > 1 ? 'These folders are' : 'This folder is'} inside the runtime folder of a plugin checkout, which the plugin's repository protects:`, '', ...folders, '',
        `Remove ${folders.length > 1 ? 'them' : 'it'} too? Choose Cancel to keep everything.`].join('\n');
}

// Removal from the console is offered only on this computer's own page, never the phone.
export const isLocalPage = (location) => ['127.0.0.1', 'localhost'].includes(String(location?.hostname ?? ''));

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

// A task of the status document, or one of its finished tasks, which carry a title only.
export function taskEntry(project, taskId) {
    const find = (list) => (Array.isArray(list) ? list.find((entry) => entry?.taskId === taskId) : null) ?? null;
    return find(project?.tasks) ?? find(project?.finishedTasks);
}

// The browser tab title of a screen, by route name and parameters.
export function pageTitle(route, params = {}, document = null) {
    const project = params.projectId ? (document?.projects ?? []).find((entry) => entry?.projectId === params.projectId) ?? null : null;
    const factory = project ? factoryTitle(project) : params.projectId ?? null;
    const task = params.taskId ? taskEntry(project, params.taskId)?.title ?? params.taskId : null;
    const parts = {
        factory: [factory], 'metrics-factory': ['Metrics', factory], metrics: ['Metrics'],
        inbox: ['Inbox'], conversation: [task, factory], pair: ['Pair'],
    }[route] ?? [];
    return [...parts.filter(Boolean), 'Factory console'].join(DOT);
}
