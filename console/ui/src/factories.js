// How the interface names factories and which ones it shows, from the status
// document (docs/status-json.md). Plain functions without React, so the Node
// tests use them too.

import { operatorWaiting } from './tasks.js';

const DOT = ' \u00B7 ';
export const PROVIDER_NAMES = { claude: 'Claude', codex: 'Codex', google: 'Gemini' };

// Whether the provider of a launcher row (/api/launchers) can take work.
export function providerReady(row) {
    if (row?.attached) return true;
    if (row?.runtime === 'codex') return ['idle', 'working'].includes(row.process);
    if (row?.runtime === 'google') return row.process === 'on demand';
    return row?.process === 'running';
}

// The one rule for "running", behind the Start/Stop button, the indicator, the
// order and the counts: the native scheduler is alive or, when the project
// settings disable the scheduler, the provider is ready. Without a launcher
// row the scheduler decides; an unreadable factory is not running.
export function factoryRunning(project, row) {
    if (!project?.ok) return false;
    return row?.schedulerEnabled === false ? providerReady(row) : project.scheduler?.alive === true;
}

// Whether the factory screen still needs /api/launchers, which lists every
// factory and session in a PowerShell process. One read says whether the
// scheduler is disabled; only then does the provider decide and the screen
// keep reading. An old or unreadable record needs none.
export function factoryNeedsLaunchers(project, row, checked) {
    if (!project?.ok || isOrphaned(project)) return false;
    return !checked || row?.schedulerEnabled === false;
}

// What the indicator says: running, paused (running with a paused queue),
// stopped, or checking while the first session check (checked: false) could
// still find a ready provider behind a scheduler that is not alive.
export function runState(project, row, checked = true) {
    if (factoryRunning(project, row)) return project.paused ? 'paused' : 'running';
    return project?.ok && !checked && !row?.runtime ? 'checking' : 'stopped';
}

// The one Start/Stop button. notice is the action this page is sending;
// settling is the outcome of a finished one ({ running }) that the status
// document does not show yet, so the button never offers the action just done.
export function startStopButton(project, row, { checked = true, notice = null, settling = null } = {}) {
    const running = factoryRunning(project, row);
    const sending = notice?.busy && ['start', 'stop'].includes(notice.action) ? notice.action : null;
    const moving = sending ?? (settling && settling.running !== running ? (settling.running ? 'start' : 'stop') : null);
    if (moving) return { action: moving, label: moving === 'start' ? 'Starting...' : 'Stopping...', busy: true };
    if (runState(project, row, checked) === 'checking') return { action: null, label: 'Checking...', busy: true };
    return running ? { action: 'stop', label: 'Stop', busy: false } : { action: 'start', label: 'Start', busy: false };
}

// How long the button waits for the status document to show a finished action.
// The refresh after an action can join a status read that began before it. The
// next read starts at least 20 s after that one ends (STATUS_CHANGE_MIN_MS in
// console/server/config.js), plus up to 2 s for the probe. 45 s leaves about
// 11 s for each of the two reads; factory status takes several seconds.
export const SETTLE_MS = 45_000;

// The actions that change whether a factory runs, and what each result leaves
// it in. Any other action leaves a pending outcome alone.
const SETTLED = { started: true, 'scheduler-start': true, 'scheduler-restart': true, stopped: false, 'scheduler-stop': false };
export const changesRunning = (action) => ['start', 'stop', 'scheduler-start', 'scheduler-stop', 'scheduler-restart'].includes(action);

// The outcome to wait for after a result of the launch route, or null. With
// the scheduler disabled the provider decides, and the session check after
// the action reads that.
export function settlingAfter(result, row) {
    if (row?.schedulerEnabled === false || !Object.hasOwn(SETTLED, result ?? '')) return null;
    return { running: SETTLED[result] };
}

// Whether the provider has a session Stop would end.
export const providerActive = (row) => row?.process === (row?.runtime === 'codex' ? 'working' : 'running');

// An attached Codex or Gemini terminal must be closed before the factory stops.
export const mustCloseTerminal = (row) => Boolean(row?.attached) && row.runtime !== 'claude';

// Everything the Start/Stop button shows and does. send is the action a press
// sends, null while the button is blocked. An unpaired page is not blocked:
// its press explains how to pair.
export function startStopControl(project, row, { paired = true, error = '', batch = false, checked = true, notice = null, settling = null } = {}) {
    const button = startStopButton(project, row, { checked, notice, settling });
    const stopping = button.action === 'stop' && !button.busy;
    const nothingToStop = stopping && !project.scheduler?.alive && !providerActive(row) && !row?.attached;
    const unavailable = !Object.hasOwn(PROVIDER_NAMES, row?.runtime ?? '') || Boolean(error);
    const guarded = Boolean(row?.busy || notice?.busy || batch || unavailable || row?.pending || (stopping && mustCloseTerminal(row)) || nothingToStop);
    const blocked = button.busy || (paired && guarded);
    return { ...button, nothingToStop, blocked, send: blocked ? null : button.action };
}

// What the page asks before an action, null when it asks nothing. The stop
// texts follow Stop-ConsoleBackground in scripts/console-launch.ps1: the
// scheduler stops first, and the provider only when no worker is running.
export function launchConfirmation(project, row, action) {
    if (action !== 'stop' && action !== 'provider-stop') return null;
    const name = PROVIDER_NAMES[row?.runtime];
    const title = factoryTitle(project);
    const kept = 'Conversation history and the queue are kept.';
    if (action === 'provider-stop') {
        const effect = { claude: 'Claude will disconnect. An active response may be interrupted.',
            codex: 'Only this thread will be interrupted. The shared Codex server stays available.' }[row?.runtime];
        return [`Stop ${name} for ${title}?`, effect, kept].filter(Boolean).join('\n\n');
    }
    const effects = {
        claude: ['If no workers are running, Claude disconnects too. An active response may be interrupted.',
            'If workers are running, they finish their tasks and Claude stays connected. Stop Claude separately afterwards.'],
        codex: ['If no workers are running, this Codex thread is interrupted too. The shared Codex server stays available.',
            'If workers are running, they finish their tasks and the Codex thread is not interrupted. Stop Codex separately afterwards if needed.'],
    }[row?.runtime] ?? ['If workers are running, they finish their tasks.'];
    return [`Stop factory ${title}?`, 'The scheduler stops and starts no new work.', ...effects, kept].join('\n\n');
}

// The favorites Start favorites counts and starts: not running, with a known
// provider and no pending launch, rotation or action, and no start of this
// page (notice, settling) under way. When Start leaves the scheduler alone
// (startWithOrchestrator: false), a ready provider leaves it nothing to do.
export function startableFavorites(projects, rows, { notice = {}, settling = {} } = {}) {
    return projects.filter((project) => {
        const id = project.projectId;
        const row = rows.get(id);
        return project.ok && row?.favorite && row.runtime && !row.pending && !row.busy && !notice[id]?.busy && !settling[id]?.running &&
            !factoryRunning(project, row) && !(row.schedulerAuto === false && providerReady(row));
    });
}

// The overview order within a group: the shown title, then the folder name,
// both ignoring case, then the ID.
export function byTitle(a, b) {
    const compare = (left, right) => String(left ?? '').localeCompare(String(right ?? ''), undefined, { sensitivity: 'accent' });
    return compare(factoryTitle(a), factoryTitle(b)) || compare(a?.name, b?.name) ||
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

// The overview: the running factories and the others, each by title, the
// machine figures over both, and the old records it leaves out, so they stay
// discoverable. rows are the launcher rows by project ID.
export function overview(document, rows = new Map()) {
    const listed = (document?.projects ?? []).filter(Boolean);
    const sorted = listed.filter((project) => !isOrphaned(project)).sort(byTitle);
    const isRunning = (project) => factoryRunning(project, rows.get(project.projectId));
    const running = sorted.filter(isRunning);
    const notRunning = sorted.filter((project) => !isRunning(project));
    const projects = [...running, ...notRunning];
    const shadowed = document?.machine?.shadowedProjects ?? [];
    const pluginHomes = document?.machine?.pluginRuntimeHomes ?? [];
    const hiddenRecords = listed.filter(isOrphaned).map((project) => oldRecord(project, shadowed, Date.now(), pluginHomes));
    const readable = projects.filter((project) => project.ok);
    const sum = (value) => readable.reduce((total, project) => total + (Number(value(project)) || 0), 0);
    return {
        projects,
        running,
        notRunning,
        hidden: hiddenRecords.length,
        hiddenRecords,
        machine: document?.machine ? {
            projectCount: projects.length,
            runningCount: running.length,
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
