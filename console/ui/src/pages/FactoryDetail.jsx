import { useState } from 'react';
import { Card, SecondaryButton, Stat, StatusBadge } from '../components/base.jsx';
import GapBanner, { EventReadBanner } from '../components/GapBanner.jsx';
import SearchPanel from '../components/SearchPanel.jsx';
import { orphanNotice } from '../factories.js';
import { useNow, useRefetched } from '../live.js';
import { paths } from '../routes.js';
import { ageSince, groupTasks, operatorWaiting } from '../tasks.js';
import { FactoryName, OrphanedRecord, StatusBanner, WaitingTypes } from './FactoryList.jsx';
import TaskPanel from './TaskPanel.jsx';

const GROUPS = [
    { key: 'waiting', title: 'Waiting for you', empty: 'Nothing waits for you.' },
    { key: 'running', title: 'Running', empty: 'No task is running.' },
    { key: 'ai', title: 'In progress: AI action or CI', empty: null },
    { key: 'queued', title: 'Queued', empty: 'No task is queued.' },
    { key: 'parked', title: 'Parked', empty: null },
    { key: 'finished', title: 'Recent done and failed', empty: 'No finished task in the event log.' },
];
const FINISHED_TONE = { done: 'ok', removed: 'superseded', failed: 'error' };

function TaskRow({ projectId, task, group, now, open, onToggle, refreshKey }) {
    const age = ageSince(task.createdAt, now);
    const changed = ageSince(task.changedAt, now);
    const badge = group === 'finished'
        ? <StatusBadge status={FINISHED_TONE[task.status] ?? 'idle'} label={task.status} />
        : <StatusBadge status={group === 'waiting' ? 'paused' : group === 'running' || group === 'ai' ? 'running' : 'idle'} label={task.waitsFor?.label ?? task.label ?? task.stage ?? task.status} />;
    const aiReason = group === 'ai' ? task.action?.reason ?? task.reason ?? task.stateText : null;
    return (
        <li data-testid={`task-${group}`}>
            <div className="flex items-start gap-2 px-4 py-3">
                <button type="button" onClick={onToggle} aria-expanded={open} className="flex min-w-0 flex-1 items-start gap-2 text-left">
                    <span className={'mt-0.5 inline-block text-xs text-muted-foreground transition-transform ' + (open ? 'rotate-90' : '')} aria-hidden="true">&#9654;</span>
                    <span className="min-w-0 flex-1">
                        <span className="block truncate font-medium">{task.title ?? task.taskId}</span>
                        <span className="block truncate text-xs text-muted-foreground">
                            {task.taskId}{task.stage && group !== 'finished' ? ` - ${task.stage}` : ''}
                            {age ? ` - age ${age}` : ''}{changed ? ` - changed ${changed} ago` : ''}
                        </span>
                        {group === 'waiting' && (task.waitsFor?.reason ?? task.stateText) && <span className="block break-words text-xs text-caution">{task.waitsFor?.reason ?? task.stateText}</span>}
                        {aiReason && <span className="block break-words text-xs text-info">{task.owner === 'ci' ? 'CI' : 'Orchestrator'}{task.waitingOn ? ` (${task.waitingOn})` : ''}: {aiReason}</span>}
                        {task.source === 'events' && <span className="block text-xs text-info">From the event log; the status read has not caught up yet.</span>}
                        {task.source === 'status' && task.replayed && <span className="block text-xs text-info">Events since the status read: {task.replayed}</span>}
                    </span>
                </button>
                {badge}
            </div>
            <div className="flex gap-4 px-4 pb-3 ps-10 text-xs font-medium">
                <a className="text-primary hover:underline" href={paths.inbox(projectId, task.taskId)}>Questions</a>
                <a className="text-primary hover:underline" href={paths.conversation(projectId, task.taskId)}>Conversation</a>
            </div>
            {open && <TaskPanel projectId={projectId} taskId={task.taskId} refreshKey={refreshKey} />}
        </li>
    );
}

// The factory screen: status, the event log read state and its tasks by state.
// Its metrics are at #/metrics/<id>.
export default function FactoryDetail({ projectId, status, readState, eventsVersion, onBack, onMetrics }) {
    const { value: detail, error } = useRefetched(`/api/factories/${encodeURIComponent(projectId)}`, eventsVersion);
    const [openTask, setOpenTask] = useState(null);
    const now = useNow();
    const live = status?.document?.projects?.find((entry) => entry.projectId === projectId) ?? null;
    const project = live ?? detail?.project ?? null;
    const statusAt = live ? status.document.generatedAt : null;
    const groups = groupTasks(project, detail?.history ?? [], { statusAt });
    const waiting = project?.ok ? operatorWaiting(project) : null;
    const events = readState ?? detail?.events ?? null;
    // A direct link to an old record says what it is instead of showing a stopped factory.
    if (orphanNotice(project)) return <OrphanedRecord project={project} status={status} />;
    return (
        <div className="space-y-4">
            <div className="flex gap-2">
                <SecondaryButton onClick={onBack}>Back</SecondaryButton>
                <SecondaryButton onClick={onMetrics}>Metrics</SecondaryButton>
            </div>
            <StatusBanner status={status} />
            {error && <GapBanner tone="danger" title="The factory could not be read">{error}</GapBanner>}
            {project && !project.ok && <GapBanner tone="danger" title="The factory state is unreadable">{project.error?.message}</GapBanner>}
            {project?.ok && (
                <Card className="space-y-3 p-4">
                    <div className="flex items-center gap-2">
                        <h1 className="min-w-0 flex-1 truncate text-lg font-semibold"><FactoryName project={project} /></h1>
                        {project.paused && <StatusBadge status="paused" />}
                        <StatusBadge status={project.state} />
                    </div>
                    <p className="flex min-w-0 items-center gap-1.5 text-sm text-muted-foreground">
                        Scheduler <StatusBadge status={project.scheduler?.health} /> <span className="truncate">{project.scheduler?.summary}</span>
                    </p>
                    {!project.freshness?.keptCurrent && <GapBanner tone="info" title="Saved state, not kept current">No healthy scheduler reconciles this factory; the state is {project.freshness?.stateAgeSeconds ?? '?'} s old.</GapBanner>}
                    <div className="grid grid-cols-3 gap-3">
                        <Stat label="Active workers" value={`${project.capacity?.activeWorkers ?? 0}/${project.capacity?.limit ?? 0}`} />
                        <Stat label="Waiting on you" value={waiting.total} tone={waiting.total ? 'text-danger' : 'text-foreground'} />
                        <Stat label="Unfinished" value={project.counts?.unfinished ?? 0} />
                    </div>
                    <WaitingTypes waiting={waiting} />
                </Card>
            )}
            <EventReadBanner readState={events} />
            {project?.ok && (project.tasks ?? []).length > 0 && <SearchPanel projectId={projectId} from={paths.factory(projectId)} label="Search task conversations" />}
            {project?.ok && GROUPS.map(({ key, title, empty }) => {
                const tasks = groups[key];
                if (!tasks.length && !empty) return null;
                return (
                    <section key={key} className="space-y-2" data-testid={`group-${key}`}>
                        <h2 className="text-xs font-semibold uppercase tracking-wide text-muted-foreground">{title} ({tasks.length})</h2>
                        <Card as="ul" className="divide-y divide-border overflow-hidden">
                            {!tasks.length && <li className="p-4 text-sm text-muted-foreground">{empty}</li>}
                            {tasks.map((task) => (
                                <TaskRow key={task.taskId} projectId={projectId} task={task} group={key} now={now} refreshKey={eventsVersion}
                                    open={openTask === task.taskId} onToggle={() => setOpenTask(openTask === task.taskId ? null : task.taskId)} />
                            ))}
                        </Card>
                    </section>
                );
            })}
        </div>
    );
}
