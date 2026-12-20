import GapBanner from './GapBanner.jsx';

// What the session index could not return, from /conversation's problems and
// notices. Each session is listed by name; nothing is folded into a count.
const PROBLEM_TITLES = {
    'not-indexed': 'not indexed', missing: 'transcript missing', rejected: 'path rejected', unreadable: 'unreadable',
    unscoped: 'unscoped', 'partial-last-line': 'last line still being written',
};

function who(item) {
    return item.sessionId ? `${item.role ?? 'session'} ${item.sessionId}${item.attempt ? ` (attempt ${item.attempt})` : ''}: ` : '';
}

export function describeProblem(problem) {
    const title = problem.kind === 'unscoped' && problem.role === 'orchestrator' ? 'Google orchestrator turns not shown' : (PROBLEM_TITLES[problem.kind] ?? problem.kind);
    return `${who(problem)}${title}${problem.reason ? ` - ${problem.reason}` : ''}`;
}

export default function SessionNotices({ conversation }) {
    if (!conversation) return null;
    const problems = conversation.problems ?? [];
    const notices = (conversation.notices ?? []).filter((notice) => notice.kind !== 'no-reviewer-entries');
    const noReviewer = (conversation.notices ?? []).find((notice) => notice.kind === 'no-reviewer-entries');
    return (
        <>
            {conversation.error && <GapBanner tone="danger" title="Sessions could not be read">{conversation.error.message}</GapBanner>}
            {conversation.reconcile?.error && <GapBanner tone="caution" title="Reconciliation failed; the index can be behind">{conversation.reconcile.error.message}</GapBanner>}
            {problems.length > 0 && <GapBanner tone="caution" title="Some sessions are not fully shown" items={problems.map(describeProblem)} testId="session-problems" />}
            {notices.length > 0 && <GapBanner tone="caution" title="Some turns are not shown" items={notices.map((notice) => `${who(notice)}${notice.reason}`)} testId="session-notices" />}
            {noReviewer && <GapBanner tone="info" title="No reviewer turns" testId="no-reviewer">{noReviewer.reason}</GapBanner>}
        </>
    );
}
