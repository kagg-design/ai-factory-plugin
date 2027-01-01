import { useState } from 'react';
import { LaunchBar, LaunchControls, useLaunchers } from '../components/LaunchControls.jsx';
import { Card, NavBadge, RunIndicator, SecondaryButton, Stat, StatusBadge } from '../components/base.jsx';
import GapBanner, { EventReadBanner } from '../components/GapBanner.jsx';
import { factorySubtitle, factoryTitle, isLocalPage, orphanNotice, orphanReasonText, overview, pluginRuntimeConfirmation, recordedActiveNote, removalConfirmation, runState, taskEntry } from '../factories.js';
import { postJson, useNow, usePairing } from '../live.js';
import { paths } from '../routes.js';
import { ageSince, aiWaiting, eventLabel, localDateTime, operatorWaiting, schedulerView } from '../tasks.js';

export function StatusBanner({ status, loadError }) {
    if (loadError) return <GapBanner tone="danger" title="The console service did not answer" testId="load-error">{loadError}</GapBanner>;
    if (!status?.error) return null;
    if (!status.document) return <GapBanner tone="danger" title="Factory status cannot be shown" testId="status-error">{status.error.message}</GapBanner>;
    return (
        <GapBanner tone="caution" title="Showing the last status that could be read" testId="status-stale">
            {status.error.message} Last good read: {status.fetchedAt ? localDateTime(status.fetchedAt) : 'unknown'}.
        </GapBanner>
    );
}

// The waiting items by type, as the status document reports them: "GO 1 - Questions 2".
export function WaitingTypes({ waiting }) {
    if (!waiting.byType.length) return null;
    return (
        <p className="mt-2 flex flex-wrap gap-1.5 text-xs" data-testid="waiting-types">
            {waiting.byType.map((entry) => <StatusBadge key={entry.type} status="paused" label={`${entry.label} ${entry.count}`} />)}
        </p>
    );
}

// The status title, with the folder name beside it when the two differ: "Payments · billing-service".
export function FactoryName({ project }) {
    const subtitle = factorySubtitle(project);
    return (
        <>
            {factoryTitle(project)}
            {subtitle && <span className="ms-1.5 text-xs font-normal text-muted-foreground" data-testid="factory-folder">&middot; {subtitle}</span>}
        </>
    );
}

// The running indicator of a card and of the factory screen. It says Paused
// for a running factory; a stopped one keeps the pause as a badge, because
// Start leaves the queue paused.
export function FactoryState({ project, state }) {
    return (
        <>
            {project.paused && state !== 'paused' && <StatusBadge status="paused" label="queue paused" />}
            <RunIndicator state={state} />
        </>
    );
}

// A direct link to an old record, or to one of its tasks: what it is, and the way back.
export function OrphanedRecord({ project, status }) {
    const notice = orphanNotice(project);
    return (
        <div className="space-y-4">
            <StatusBanner status={status} />
            <Card className="space-y-2 p-4" data-testid="factory-orphaned">
                <h1 className="truncate text-lg font-semibold">{notice.title}: <FactoryName project={project} /></h1>
                <p className="break-words text-sm text-muted-foreground">{notice.text}</p>
                <a className="inline-block text-sm font-medium text-primary hover:underline" href={paths.overview()}>Back to the factories</a>
            </Card>
        </div>
    );
}

// One old record: what it is, where it lives, and how to remove it: the
// PowerShell command, and on this computer's paired page a Remove button whose
// confirmation names the exact folder, with a second one naming each folder in
// a plugin checkout's runtime folder. A record with a task or session still
// recorded as active has no button. factory purge record checks it again.
function HiddenRecord({ record, canRemove }) {
    const [state, setState] = useState({ sending: false, error: null, done: false });
    async function removeRecord() {
        if (!window.confirm(removalConfirmation(record, localDateTime))) return;
        const plugin = pluginRuntimeConfirmation(record);
        if (plugin && !window.confirm(plugin)) return;
        setState({ sending: true, error: null, done: false });
        try {
            await postJson(`/api/factories/${encodeURIComponent(record.projectId)}/remove-record`, {
                folder: record.folder, copies: record.copies, force: record.recentlyWritten, pluginRuntimeFolders: record.pluginRuntimeFolders,
            });
            setState({ sending: false, error: null, done: true });
        } catch (failure) {
            setState({ sending: false, error: failure.message, done: false });
        }
    }
    const powershellOnly = recordedActiveNote(record);
    const recent = (folder) => record.recentCopies.some((copy) => copy.folder === folder);
    const written = record.stateWrittenAt && `${localDateTime(record.stateWrittenAt)}${recent(record.folder) ? ' (within 7 days: it may still be a live factory, so removal needs -Force)' : ''}`;
    const marks = (folder) => `${record.pluginRuntimeFolders.includes(folder) ? ' (in a plugin checkout)' : ''}${recent(folder) ? ' (written within 7 days)' : ''}`;
    const rows = [['Runtime folder', record.folder && `${record.folder}${record.pluginRuntimeFolders.includes(record.folder) ? ' (in a plugin checkout)' : ''}`], ['Runtime home', record.runtimeHome],
        ...record.copies.slice(1).map((copy, index) => [`Copy ${index + 2} (another runtime home)`, copy ? `${copy}${marks(copy)}` : 'cannot be named']),
        ['Configured repo', record.configRepo ?? 'none'], ['Repository', record.repositoryPath], ['State last written', written], ['Reason', orphanReasonText(record.orphanReason)]];
    return (
        <li className="space-y-1 break-words rounded-md border border-border p-2" data-testid="hidden-record">
            <p><span className="font-medium text-foreground">{record.title}</span> &middot; <span className="font-mono">{record.projectId}</span></p>
            <dl className="grid grid-cols-[auto,1fr] gap-x-3">
                {rows.filter(([, value]) => value).map(([label, value]) => (
                    <div key={label} className="contents"><dt>{label}</dt><dd className="min-w-0 break-all font-mono">{value}</dd></div>
                ))}
            </dl>
            <p>Remove it in PowerShell (the first command only previews): <code className="block break-all font-mono text-foreground">{record.preview}</code><code className="block break-all font-mono text-foreground">{record.command}</code></p>
            {powershellOnly && <p data-testid="remove-record-powershell">{powershellOnly}</p>}
            {canRemove && !powershellOnly && !state.done && <SecondaryButton onClick={removeRecord} disabled={state.sending || record.copies.includes(null)} data-testid="remove-record">{state.sending ? 'Removing...' : 'Remove'}</SecondaryButton>}
            {state.done && <p className="text-success">Removed; the overview updates with the next status read.</p>}
            {state.error && <p className="text-danger" data-testid="remove-record-error">{state.error}</p>}
        </li>
    );
}

// The old records the overview leaves out, listed on demand below the cards,
// so a factory taken for one by mistake can still be found and an old one removed.
function HiddenRecords({ records }) {
    const pairing = usePairing();
    if (!records.length) return null;
    const count = records.length;
    const canRemove = pairing === 'paired' && isLocalPage(window.location);
    return (
        <details className="text-xs text-muted-foreground" data-testid="hidden-records">
            <summary className="cursor-pointer select-none">
                {count === 1 ? 'One old factory record' : `${count} old factory records`} without a repository {count === 1 ? 'is' : 'are'} not shown.
            </summary>
            {!canRemove && <p className="mt-1.5" data-testid="hidden-records-powershell">This page has no Remove button: from here, removal runs only in PowerShell. The button is only on this computer's own page, once it is paired.</p>}
            <ul className="mt-1.5 space-y-1.5" data-testid="hidden-record-list">
                {records.map((record) => <HiddenRecord key={record.projectId} record={record} canRemove={canRemove} />)}
            </ul>
        </details>
    );
}

// The newest event of the factory's log, so a change shows before the next status read.
// It comes with /api/factories and then with each `events` message of the stream.
// The event type reads as words, its task by title with the ID beside it.
function LastEvent({ event: last, project, now }) {
    if (!last) return null;
    const age = ageSince(last.ts, now);
    const title = last.taskId ? taskEntry(project, last.taskId)?.title : null;
    const task = last.taskId ? ` \u00B7 ${title ? `${title} (${last.taskId})` : last.taskId}` : '';
    return (
        <p className="mt-2 truncate text-xs text-muted-foreground" data-testid="last-event" title={last.type}>
            Last event: {eventLabel(last.type)}{task}{age ? `, ${age} ago` : ''}
        </p>
    );
}

// The scheduler line of a card and of the factory screen.
export function SchedulerLine({ project, className }) {
    const view = schedulerView(project);
    if (!view.status) return null;
    return (
        <p className={`flex min-w-0 items-center gap-1.5 text-muted-foreground ${className}`} data-testid="scheduler-line">
            Scheduler <StatusBadge status={view.status} label={view.label} />
            <span className="truncate">{view.summary}</span>
        </p>
    );
}

function FactoryCard({ project, readState, lastEvent, now, onOpen, launch }) {
    if (!project.ok) {
        return (
            <Card className="border border-danger/30 p-4" data-testid="factory-error">
                <div className="flex items-center justify-between gap-2">
                    <h4 className="truncate font-semibold text-foreground"><FactoryName project={project} /></h4>
                    <StatusBadge status="error" label="unreadable" />
                </div>
                <p className="mt-1 break-words text-sm text-danger">{project.error?.message ?? 'The factory could not be read.'}</p>
            </Card>
        );
    }
    const waiting = operatorWaiting(project);
    return (
        <Card data-testid="factory-card">
            <button type="button" onClick={onOpen} className="block w-full rounded-lg p-4 text-left transition hover:ring-2 hover:ring-primary/30 focus:outline-none focus-visible:ring-2 focus-visible:ring-primary">
            <div className="flex items-center gap-2">
                <h4 className="min-w-0 flex-1 truncate font-semibold text-foreground">
                    <FactoryName project={project} />
                    <NavBadge count={waiting.total} label={`${waiting.total} waiting on you`} />
                </h4>
                <FactoryState project={project} state={runState(project, launch.rows.get(project.projectId), launch.checked)} />
            </div>
            <div className="mt-3 grid grid-cols-3 gap-3">
                <Stat label="Active workers" value={`${project.capacity?.activeWorkers ?? 0}/${project.capacity?.limit ?? 0}`} />
                <Stat label="Waiting on you" value={waiting.total} tone={waiting.total ? 'text-danger' : 'text-foreground'} />
                <Stat label="AI or CI" value={aiWaiting(project)} />
            </div>
            <WaitingTypes waiting={waiting} />
            <LastEvent event={lastEvent} project={project} now={now} />
            {readState && <div className="mt-3"><EventReadBanner readState={readState} /></div>}
            </button>
            <LaunchControls project={project} launch={launch} scheduler={<SchedulerLine project={project} className="text-xs" />} />
        </Card>
    );
}

// Every factory of the status document but old records without a repository,
// the running ones first; the old records are listed at the bottom.
export default function FactoryList({ status, loadError, readStates, lastEvents = {}, onOpen }) {
    const launch = useLaunchers();
    const now = useNow();
    const document = status?.document;
    const { projects, running, notRunning, hiddenRecords, machine } = overview(document, launch.rows);
    const group = (key, title, list) => (list.length === 0 ? [] : [
        <h3 key={key} className="text-sm font-semibold text-muted-foreground" data-testid={key}>{title} ({list.length})</h3>,
        ...list.map((project) => (
            <FactoryCard key={project.projectId} project={project} launch={launch} readState={readStates[project.projectId]} lastEvent={lastEvents[project.projectId]} now={now} onOpen={() => onOpen(project.projectId)} />
        )),
    ]);
    return (
        <div className="space-y-4">
            <StatusBanner status={status} loadError={loadError} />
            {machine && (
                <Card className="grid grid-cols-3 gap-3 p-4" data-testid="machine-summary">
                    <Stat label="Factories running" value={`${machine.runningCount}/${machine.projectCount}`} />
                    <Stat label="Active workers" value={machine.activeWorkers} />
                    <Stat label="Waiting on you" value={machine.operatorItems} tone={machine.operatorItems ? 'text-danger' : 'text-foreground'} />
                </Card>
            )}
            {!status && !loadError && <p className="text-sm text-muted-foreground">Reading factory status...</p>}
            {document && projects.length === 0 && <p className="text-sm text-muted-foreground">No factories on this machine.</p>}
            {projects.length > 0 && <LaunchBar projects={projects} launch={launch} />}
            {/* One keyed list: a card that changes its group moves, so it keeps its state and the keyboard focus. */}
            {[...group('group-running', 'Running', running), ...group('group-not-running', 'Not running', notRunning)]}
            <HiddenRecords records={hiddenRecords} />
        </div>
    );
}
