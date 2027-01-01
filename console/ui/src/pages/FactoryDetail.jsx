import { useState } from 'react';
import { useLaunchers } from '../components/LaunchControls.jsx';
import { Card, SecondaryButton, Stat, StatusBadge } from '../components/base.jsx';
import GapBanner, { EventReadBanner } from '../components/GapBanner.jsx';
import SearchPanel from '../components/SearchPanel.jsx';
import { factoryNeedsLaunchers, orphanNotice, runState } from '../factories.js';
import { taskInbox } from '../inbox-view.js';
import { useNow, useRefetched } from '../live.js';
import { paths } from '../routes.js';
import { ageSince, failureOf, groupTasks, operatorWaiting } from '../tasks.js';
import { FactoryName, FactoryState, OrphanedRecord, SchedulerLine, StatusBanner, WaitingTypes } from './FactoryList.jsx';
import TaskPanel from './TaskPanel.jsx';

const GROUPS = [
    { key: 'waiting', title: 'Waiting for you', empty: 'Nothing waits for you.' },
    { key: 'running', title: 'Running', empty: 'No task is running.' },
    { key: 'ai', title: 'In progress: AI action or CI', empty: null },
    { key: 'closing', title: 'Done: report or source completion pending', empty: null },
    { key: 'failed', title: 'Failed', empty: null },
    { key: 'queued', title: 'Queued', empty: 'No task is queued.' },
    { key: 'parked', title: 'Parked', empty: null },
    { key: 'finished', title: 'Recently finished', empty: 'No finished task in the event log.' },
];
const FINISHED_TONE = { done: 'ok', removed: 'superseded', rejected: 'superseded', failed: 'error' };

// Where a task's inbox link goes and what it says: its question count, else
// its decision or other items; none for a task the inbox holds nothing of.
function InboxLink({ projectId, taskId, inbox }) {
    if (!taskId || !inbox) return null;
    const held = taskInbox(inbox, projectId, taskId);
    const text = held.records ? `Questions (${held.questions})` : held.decision ? 'Decision in the inbox' : held.other ? 'In the inbox' : null;
    return text && <a className="text-primary hover:underline" href={paths.inbox(projectId, taskId)} data-testid="task-inbox-link">{text}</a>;
}

function TaskRow({ projectId, task, group, now, open, onToggle, refreshKey, inbox }) {
    const age = ageSince(task.createdAt, now);
    const changed = ageSince(task.changedAt, now);
    const badge = group === 'finished' || group === 'failed'
        ? <StatusBadge status={FINISHED_TONE[task.status] ?? 'idle'} label={task.status} />
        : <StatusBadge status={group === 'waiting' ? 'paused' : group === 'running' || group === 'ai' ? 'running' : 'idle'} label={task.waitsFor?.label ?? task.label ?? task.stage ?? task.status ?? task.action?.label} />;
    const isAction = group === 'ai' || group === 'closing';
    const aiReason = isAction ? task.action?.reason ?? task.reason ?? task.stateText : null;
    const command = task.source === 'item' ? task.command : isAction ? task.action?.command ?? null : null;
    const failure = group === 'failed' ? failureOf(task) : null;
    return (
        <li data-testid={`task-${group}`}>
            <div className="flex items-start gap-2 px-4 py-3">
                <button type="button" onClick={onToggle} disabled={!task.taskId} aria-expanded={task.taskId ? open : undefined} className="flex min-w-0 flex-1 items-start gap-2 text-left">
                    <span className={'mt-0.5 inline-block text-xs text-muted-foreground transition-transform ' + (open ? 'rotate-90' : '') + (task.taskId ? '' : ' invisible')} aria-hidden="true">&#9654;&#xFE0E;</span>
                    <span className="min-w-0 flex-1">
                        <span className="block truncate font-medium">{task.title ?? task.taskId ?? 'The factory itself'}</span>
                        <span className="block truncate text-xs text-muted-foreground">
                            {task.title ? task.taskId : task.taskId ? 'no title in the status document' : 'no task'}{task.stage && group !== 'finished' ? ` - ${task.stage}` : ''}
                            {age ? ` - age ${age}` : ''}{changed ? ` - changed ${changed} ago` : ''}
                        </span>
                        {group === 'waiting' && (task.waitsFor?.reason ?? task.stateText) && <span className="block break-words text-xs text-caution">{task.waitsFor?.reason ?? task.stateText}</span>}
                        {aiReason && <span className="block break-words text-xs text-info">{task.owner === 'ci' ? 'CI' : 'Orchestrator'}{task.waitingOn ? ` (${task.waitingOn})` : ''}: {aiReason}</span>}
                        {command && <span className="block break-all text-xs text-muted-foreground">Run: <code className="font-mono">{command}</code></span>}
                        {failure && <span className="block break-words text-xs text-danger" data-testid="failure-reason">{failure.reason ?? 'The status document gives no reason.'}</span>}
                        {failure?.command && <span className="block break-all text-xs text-muted-foreground">What to do: <code className="font-mono">{failure.command}</code></span>}
                        {task.source === 'events' && group !== 'finished' && <span className="block text-xs text-info">From the event log; the status read has not caught up yet.</span>}
                        {task.source === 'status' && task.replayed && <span className="block text-xs text-info">Events since the status read: {task.replayed}</span>}
                    </span>
                </button>
                {badge}
            </div>
            {task.taskId && (
                <div className="flex gap-4 px-4 pb-3 ps-10 text-xs font-medium">
                    <InboxLink projectId={projectId} taskId={task.taskId} inbox={inbox} />
                    <a className="text-primary hover:underline" href={paths.conversation(projectId, task.taskId)}>Conversation</a>
                </div>
            )}
            {open && task.taskId && <TaskPanel projectId={projectId} task={task} refreshKey={refreshKey} />}
        </li>
    );
}

// The factory screen: status, the event log read state and its tasks by state.
// Its metrics are at #/metrics/<id>.
export default function FactoryDetail({ projectId, status, readState, inbox = null, eventsVersion, onBack, onMetrics }) {
    const { value: detail, error } = useRefetched(`/api/factories/${encodeURIComponent(projectId)}`, eventsVersion);
    const [openTask, setOpenTask] = useState(null);
    const now = useNow();
    const live = status?.document?.projects?.find((entry) => entry.projectId === projectId) ?? null;
    const project = live ?? detail?.project ?? null;
    const launch = useLaunchers((rows, checked) => factoryNeedsLaunchers(project, rows.get(projectId), checked));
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
                        <FactoryState project={project} state={runState(project, launch.rows.get(projectId), launch.checked)} />
                    </div>
                    <SchedulerLine project={project} className="text-sm" />
                    {!project.freshness?.keptCurrent && <GapBanner tone="info" title="Saved state, not kept current">No healthy scheduler reconciles this factory; the state is {project.freshness?.stateAgeSeconds ?? '?'} s old.</GapBanner>}
                    <div className="grid grid-cols-3 gap-3">
                        <Stat label="Active workers" value={`${project.capacity?.activeWorkers ?? 0}/${project.capacity?.limit ?? 0}`} />
                        <Stat label="Waiting on you" value={groups.waiting.length} tone={groups.waiting.length ? 'text-danger' : 'text-foreground'} />
                        <Stat label="Unfinished" value={project.counts?.unfinished ?? 0} />
                    </div>
                    <WaitingTypes waiting={waiting} />
                </Card>
            )}
            <EventReadBanner readState={events} />
            {project?.ok && ((project.tasks ?? []).length > 0 || (project.finishedTasks ?? []).length > 0) && <SearchPanel projectId={projectId} from={paths.factory(projectId)} label="Search task conversations" />}
            {project?.ok && GROUPS.map(({ key, title, empty }) => {
                const tasks = groups[key];
                if (!tasks.length && !empty) return null;
                return (
                    <section key={key} className="space-y-2" data-testid={`group-${key}`}>
                        <h2 className="text-xs font-semibold uppercase tracking-wide text-muted-foreground">{title} ({tasks.length})</h2>
                        <Card as="ul" className="divide-y divide-border overflow-hidden">
                            {!tasks.length && <li className="p-4 text-sm text-muted-foreground">{empty}</li>}
                            {tasks.map((task) => {
                                const rowKey = task.key ?? task.taskId;
                                return (
                                    <TaskRow key={rowKey} projectId={projectId} task={task} group={key} now={now} refreshKey={eventsVersion} inbox={inbox}
                                        open={openTask === rowKey} onToggle={() => setOpenTask(openTask === rowKey ? null : rowKey)} />
                                );
                            })}
                        </Card>
                    </section>
                );
            })}
        </div>
    );
}
