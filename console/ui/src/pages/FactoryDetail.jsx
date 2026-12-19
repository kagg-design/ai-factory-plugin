import { useEffect, useState } from 'react';
import { Card, SecondaryButton, Stat, StatusBadge } from '../components/base.jsx';
import GapBanner, { EventReadBanner } from '../components/GapBanner.jsx';
import { getJson } from '../live.js';
import { StatusBanner } from './FactoryList.jsx';
import TaskPanel from './TaskPanel.jsx';

// A stub of the factory screen: status, the event log read state and the unfinished
// tasks. The full overview, conversations and metrics are separate screens.
export default function FactoryDetail({ projectId, status, readState, eventsVersion, onBack }) {
    const [detail, setDetail] = useState(null);
    const [error, setError] = useState(null);
    const [openTask, setOpenTask] = useState(null);
    const project = status?.document?.projects?.find((entry) => entry.projectId === projectId) ?? detail?.project ?? null;

    useEffect(() => {
        getJson(`/api/factories/${encodeURIComponent(projectId)}`).then((value) => { setDetail(value); setError(null); }, (failure) => setError(failure.message));
    }, [projectId, eventsVersion]);

    const events = readState ?? detail?.events ?? null;
    const replayed = detail?.events?.replayedStatuses ?? {};
    return (
        <div className="space-y-4">
            <SecondaryButton onClick={onBack}>Back</SecondaryButton>
            <StatusBanner status={status} />
            {error && <GapBanner tone="danger" title="The factory could not be read">{error}</GapBanner>}
            {project && !project.ok && <GapBanner tone="danger" title="The factory state is unreadable">{project.error?.message}</GapBanner>}
            {project?.ok && (
                <Card className="space-y-3 p-4">
                    <div className="flex items-center gap-2">
                        <h1 className="min-w-0 flex-1 truncate text-lg font-semibold">{project.name}</h1>
                        {project.paused && <StatusBadge status="paused" />}
                        <StatusBadge status={project.state} />
                    </div>
                    <p className="text-sm text-muted-foreground">{project.scheduler?.summary}</p>
                    {!project.freshness?.keptCurrent && <GapBanner tone="info" title="Saved state, not kept current">No healthy scheduler reconciles this factory; the state is {project.freshness?.stateAgeSeconds ?? '?'} s old.</GapBanner>}
                    <div className="grid grid-cols-3 gap-3">
                        <Stat label="Active workers" value={`${project.capacity?.activeWorkers ?? 0}/${project.capacity?.limit ?? 0}`} />
                        <Stat label="Waiting on you" value={project.counts?.operatorItems ?? 0} />
                        <Stat label="Unfinished" value={project.counts?.unfinished ?? 0} />
                    </div>
                </Card>
            )}
            <EventReadBanner readState={events} />
            {project?.ok && (
                <Card as="div" className="divide-y divide-border overflow-hidden">
                    {(project.tasks ?? []).length === 0 && <p className="p-4 text-sm text-muted-foreground">No unfinished tasks.</p>}
                    {(project.tasks ?? []).map((task) => (
                        <div key={task.taskId}>
                            <button type="button" onClick={() => setOpenTask(openTask === task.taskId ? null : task.taskId)} aria-expanded={openTask === task.taskId}
                                className="flex w-full items-start gap-2 px-4 py-3 text-left hover:bg-muted">
                                <span className={'mt-0.5 inline-block text-xs text-muted-foreground transition-transform ' + (openTask === task.taskId ? 'rotate-90' : '')} aria-hidden="true">&#9654;</span>
                                <span className="min-w-0 flex-1">
                                    <span className="block truncate font-medium">{task.title}</span>
                                    <span className="block truncate text-xs text-muted-foreground">{task.taskId} - {task.stateText}{replayed[task.taskId] && replayed[task.taskId] !== task.status ? ` (events: ${replayed[task.taskId]})` : ''}</span>
                                </span>
                                <StatusBadge status={task.owner === 'operator' ? 'paused' : 'idle'} label={task.label} />
                            </button>
                            {openTask === task.taskId && <TaskPanel projectId={projectId} taskId={task.taskId} refreshKey={eventsVersion} />}
                        </div>
                    ))}
                </Card>
            )}
        </div>
    );
}
