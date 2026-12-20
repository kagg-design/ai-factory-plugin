import { Card, NavBadge, Stat, StatusBadge } from '../components/base.jsx';
import GapBanner, { EventReadBanner } from '../components/GapBanner.jsx';
import { useNow } from '../live.js';
import { ageSince, operatorWaiting } from '../tasks.js';

export function StatusBanner({ status, loadError }) {
    if (loadError) return <GapBanner tone="danger" title="The console service did not answer" testId="load-error">{loadError}</GapBanner>;
    if (!status?.error) return null;
    if (!status.document) return <GapBanner tone="danger" title="Factory status cannot be shown" testId="status-error">{status.error.message}</GapBanner>;
    return (
        <GapBanner tone="caution" title="Showing the last status that could be read" testId="status-stale">
            {status.error.message} Last good read: {status.fetchedAt ?? 'unknown'}.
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

// The newest event of the factory's log, so a change shows before the next status read.
// It comes with /api/factories and then with each `events` message of the stream.
function LastEvent({ event: last, now }) {
    if (!last) return null;
    const age = ageSince(last.ts, now);
    return (
        <p className="mt-2 truncate text-xs text-muted-foreground" data-testid="last-event">
            Last event: {last.type}{last.taskId ? ` - ${last.taskId}` : ''}{age ? `, ${age} ago` : ''}
        </p>
    );
}

function FactoryCard({ project, readState, lastEvent, now, onOpen }) {
    if (!project.ok) {
        return (
            <Card className="border border-danger/30 p-4" data-testid="factory-error">
                <div className="flex items-center justify-between gap-2">
                    <h2 className="truncate font-semibold text-foreground">{project.name}</h2>
                    <StatusBadge status="error" label="unreadable" />
                </div>
                <p className="mt-1 break-words text-sm text-danger">{project.error?.message ?? 'The factory could not be read.'}</p>
            </Card>
        );
    }
    const health = project.scheduler?.health;
    const waiting = operatorWaiting(project);
    return (
        <Card as="button" type="button" onClick={onOpen} className="block w-full p-4 text-left transition hover:ring-2 hover:ring-primary/30 focus:outline-none focus-visible:ring-2 focus-visible:ring-primary" data-testid="factory-card">
            <div className="flex items-center gap-2">
                <h2 className="min-w-0 flex-1 truncate font-semibold text-foreground">
                    {project.name}
                    <NavBadge count={waiting.total} label={`${waiting.total} waiting on you`} />
                </h2>
                {project.paused && <StatusBadge status="paused" />}
                <StatusBadge status={project.state} />
            </div>
            {health && (
                <p className="mt-1 flex min-w-0 items-center gap-1.5 text-xs text-muted-foreground">
                    Scheduler <StatusBadge status={health} />
                    <span className="truncate">{project.scheduler?.summary}</span>
                </p>
            )}
            <div className="mt-3 grid grid-cols-3 gap-3">
                <Stat label="Active workers" value={`${project.capacity?.activeWorkers ?? 0}/${project.capacity?.limit ?? 0}`} />
                <Stat label="Waiting on you" value={waiting.total} tone={waiting.total ? 'text-danger' : 'text-foreground'} />
                <Stat label="AI actions" value={project.counts?.orchestratorItems ?? 0} />
            </div>
            <WaitingTypes waiting={waiting} />
            <LastEvent event={lastEvent} now={now} />
            {readState && <div className="mt-3"><EventReadBanner readState={readState} /></div>}
        </Card>
    );
}

export default function FactoryList({ status, loadError, readStates, lastEvents = {}, onOpen }) {
    const now = useNow();
    const document = status?.document;
    const projects = document?.projects ?? [];
    const machine = document?.machine;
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
            {projects.map((project) => (
                <FactoryCard key={project.projectId} project={project} readState={readStates[project.projectId]} lastEvent={lastEvents[project.projectId]} now={now} onOpen={() => onOpen(project.projectId)} />
            ))}
        </div>
    );
}
