import { StatusBadge } from '../components/base.jsx';
import GapBanner, { describeGap } from '../components/GapBanner.jsx';
import { useRefetched } from '../live.js';
import { paths } from '../routes.js';
import { eventLabel, localDateTime, taskDetailRows } from '../tasks.js';

const SHOWN = 20;
const LINK = 'text-xs font-medium text-primary hover:underline';

// What the status document and `factory inspect` say of the task: state,
// reason, commit, branch, worktree and review verdict.
function TaskDetails({ task, base, refreshKey }) {
    const { value: read, error } = useRefetched(`${base}/details`, refreshKey);
    const rows = taskDetailRows(task, read?.details ?? null);
    return (
        <div data-testid="task-details">
            <h4 className="text-xs font-semibold uppercase tracking-wide text-muted-foreground">Details</h4>
            <dl className="mt-1 grid grid-cols-[auto,1fr] gap-x-3 gap-y-0.5 text-sm">
                {rows.map(([label, value]) => (
                    <div key={label} className="contents">
                        <dt className="text-muted-foreground">{label}</dt>
                        <dd className="min-w-0 break-all font-mono text-xs leading-5">{value}</dd>
                    </div>
                ))}
            </dl>
            {!read && !error && <p className="mt-1 text-xs text-muted-foreground">Reading factory inspect...</p>}
            {(error || read?.error) && <p className="mt-1 text-xs text-caution">Commit, branch, worktree and review could not be read: {error ?? read.error.message}</p>}
        </div>
    );
}

// A task's details and its history from the event log read contract (Read-FactoryEvents -TaskId -Detailed and
// the replayed status), newest first, with every gap of the whole log inside its range shown.
// Its conversation is a screen of its own; an event with a session opens it there.
export default function TaskPanel({ projectId, task, refreshKey }) {
    const taskId = task.taskId;
    const base = `/api/factories/${encodeURIComponent(projectId)}/tasks/${encodeURIComponent(taskId)}`;
    const { value: events, error } = useRefetched(`${base}/events`, refreshKey);

    const gaps = events?.gapsInTaskRange ?? [];
    const list = events?.events ?? [];
    return (
        <div className="space-y-3 border-t border-border px-4 py-3" data-testid="task-panel">
            <TaskDetails task={task} base={base} refreshKey={refreshKey} />
            {error && <GapBanner tone="danger" title="The task could not be read">{error}</GapBanner>}
            {events?.error && <GapBanner tone="danger" title="The task's events could not be read">{events.error.message}</GapBanner>}
            {events && (events.complete === false || gaps.length > 0) && (
                <GapBanner tone="caution" title={events.complete === false ? 'Event read incomplete' : 'Events may be missing'} items={gaps.map(describeGap)} testId="task-gaps">
                    {gaps.length > 0 && 'A lost event can belong to any task; these gaps fall inside this task\'s range.'}
                </GapBanner>
            )}
            {events && (
                <div>
                    <h4 className="text-xs font-semibold uppercase tracking-wide text-muted-foreground">
                        History ({list.length} event{list.length === 1 ? '' : 's'}){events.replayedStatus && <> - replayed status <StatusBadge status="ok" label={events.replayedStatus} /></>}
                    </h4>
                    {list.length === 0 && <p className="mt-1 text-sm text-muted-foreground">The event log has no events of this task.</p>}
                    <ol className="mt-1 space-y-0.5 text-sm">
                        {list.slice(-SHOWN).reverse().map((item) => (
                            <li key={item.eventId} className="flex gap-2">
                                <span className="w-10 flex-shrink-0 text-muted-foreground">{item.seq ?? '-'}</span>
                                <span className="min-w-0 flex-1 truncate" title={item.type}>{eventLabel(item.type)}</span>
                                {item.sessionId && <a className={LINK} href={paths.conversation(projectId, taskId, { session: item.sessionId, at: item.ts, from: paths.factory(projectId) })}>conversation</a>}
                                <time className="flex-shrink-0 text-xs text-muted-foreground" dateTime={item.ts}>{item.ts ? localDateTime(item.ts) : ''}</time>
                            </li>
                        ))}
                    </ol>
                    {list.length > SHOWN && <p className="mt-1 text-xs text-muted-foreground">{list.length - SHOWN} older events are not shown.</p>}
                </div>
            )}
            {!events && !error && <p className="text-sm text-muted-foreground">Reading events...</p>}
        </div>
    );
}
