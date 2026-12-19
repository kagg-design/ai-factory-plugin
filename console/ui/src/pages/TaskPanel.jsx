import { useCallback, useEffect, useState } from 'react';
import { SecondaryButton, StatusBadge } from '../components/base.jsx';
import GapBanner, { describeGap } from '../components/GapBanner.jsx';
import { getJson } from '../live.js';

const PAGE = 20;
const PROBLEM_TITLES = {
    'not-indexed': 'not indexed', missing: 'transcript missing', rejected: 'path rejected', unreadable: 'unreadable',
    unscoped: 'unscoped', 'partial-last-line': 'last line still being written',
};

function describeProblem(problem) {
    const who = problem.sessionId ? `${problem.role ?? 'session'} ${problem.sessionId}${problem.attempt ? ` (attempt ${problem.attempt})` : ''}: ` : '';
    return `${who}${PROBLEM_TITLES[problem.kind] ?? problem.kind}${problem.reason ? ` - ${problem.reason}` : ''}`;
}

// A stub of the task screen: the task's events and one page of its conversation,
// with every gap and session problem shown. The full conversation screen is separate.
export default function TaskPanel({ projectId, taskId, refreshKey }) {
    const base = `/api/factories/${encodeURIComponent(projectId)}/tasks/${encodeURIComponent(taskId)}`;
    const [events, setEvents] = useState(null);
    const [conversation, setConversation] = useState(null);
    const [offset, setOffset] = useState(0);
    const [error, setError] = useState(null);

    const loadEvents = useCallback(() => getJson(`${base}/events`).then(setEvents, (failure) => setError(failure.message)), [base]);
    useEffect(() => { loadEvents(); }, [loadEvents, refreshKey]);
    useEffect(() => {
        setConversation(null);
        getJson(`${base}/conversation?offset=${offset}&limit=${PAGE}`).then(setConversation, (failure) => setError(failure.message));
    }, [base, offset]);

    const paging = conversation?.conversation?.paging;
    const gaps = events?.gapsInTaskRange ?? [];
    return (
        <div className="space-y-3 border-t border-border px-4 py-3" data-testid="task-panel">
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
                        Events ({events.events.length}){events.replayedStatus && <> - replayed status <StatusBadge status="ok" label={events.replayedStatus} /></>}
                    </h4>
                    <ol className="mt-1 space-y-0.5 text-sm">
                        {events.events.slice(-10).map((item) => (
                            <li key={item.eventId} className="flex gap-2"><span className="w-12 flex-shrink-0 text-muted-foreground">{item.seq ?? '-'}</span><span className="min-w-0 truncate">{item.type}</span></li>
                        ))}
                    </ol>
                </div>
            )}
            {conversation?.error && <GapBanner tone="danger" title="Sessions could not be read">{conversation.error.message}</GapBanner>}
            {conversation?.reconcile?.error && <GapBanner tone="caution" title="Reconciliation failed; the index can be behind">{conversation.reconcile.error.message}</GapBanner>}
            {conversation?.problems?.length > 0 && <GapBanner tone="caution" title="Some sessions are not fully shown" items={conversation.problems.map(describeProblem)} testId="session-problems" />}
            {conversation?.conversation && (
                <div>
                    <h4 className="text-xs font-semibold uppercase tracking-wide text-muted-foreground">
                        Conversation: {paging ? `${paging.offset + 1}-${paging.offset + paging.returned} of ${paging.total}` : 'no messages'}
                    </h4>
                    <ul className="mt-1 space-y-1 text-sm">
                        {conversation.conversation.messages.map((message) => (
                            <li key={message.anchor} className="break-words"><span className="font-medium">{message.role}</span>: {message.text || (message.tools ?? []).map((tool) => tool.name).join(', ')}</li>
                        ))}
                    </ul>
                    <div className="mt-2 flex gap-2">
                        <SecondaryButton disabled={offset === 0} onClick={() => setOffset(Math.max(0, offset - PAGE))}>Previous</SecondaryButton>
                        <SecondaryButton disabled={paging?.nextOffset == null} onClick={() => setOffset(paging.nextOffset)}>Next</SecondaryButton>
                    </div>
                </div>
            )}
            {!conversation && !error && <p className="text-sm text-muted-foreground">Reading sessions...</p>}
        </div>
    );
}
