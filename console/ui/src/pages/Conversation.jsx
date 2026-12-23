import { useCallback, useEffect, useLayoutEffect, useRef, useState } from 'react';
import { Card, SecondaryButton } from '../components/base.jsx';
import GapBanner from '../components/GapBanner.jsx';
import MessageItem from '../components/MessageItem.jsx';
import SearchPanel from '../components/SearchPanel.jsx';
import SessionNotices from '../components/SessionNotices.jsx';
import { factoryTitle, taskEntry } from '../factories.js';
import { getJson } from '../live.js';
import { backHref, paths } from '../routes.js';
import { FactoryName } from './FactoryList.jsx';

const PAGE = 50;
const EMPTY = { messages: [], lo: 0, hi: 0, total: null, meta: null, target: null, error: null, loading: true };

// Pages are joined by anchor, so a page read twice never repeats a message.
function joined(state, body, side) {
    const page = body.conversation?.paging;
    const incoming = body.conversation?.messages ?? [];
    const known = new Set(state.messages.map((message) => message.anchor));
    const fresh = incoming.filter((message) => !known.has(message.anchor));
    const offset = page?.offset ?? 0;
    return {
        ...state, meta: body, error: body.error ? body.error.message : null, total: page?.total ?? state.total ?? 0,
        messages: side === 'before' ? [...fresh, ...state.messages] : [...state.messages, ...fresh],
        lo: side === 'before' ? Math.min(state.lo, offset) : state.lo,
        hi: side === 'before' ? state.hi : Math.max(state.hi, offset + incoming.length),
    };
}

// Calls back whenever the element is near the viewport; observed again after each page.
function useNear(ref, callback, active, version) {
    useEffect(() => {
        if (!active || !ref.current) return undefined;
        const observer = new IntersectionObserver((entries) => { if (entries.some((entry) => entry.isIntersecting)) callback(); }, { rootMargin: '600px 0px' });
        observer.observe(ref.current);
        return () => observer.disconnect();
    }, [ref, callback, active, version]);
}

// A task's whole conversation: opened at a linked message, at an event's
// session, or at the latest message; earlier and later pages load on scroll.
export default function Conversation({ route, status }) {
    const { projectId, taskId, anchor, session, at } = route;
    const base = `/api/factories/${encodeURIComponent(projectId)}/tasks/${encodeURIComponent(taskId)}/conversation`;
    const [state, setState] = useState(EMPTY);
    const [ready, setReady] = useState(false);
    const current = useRef(state);
    current.current = state;
    const busy = useRef(false);
    const scrollTarget = useRef(null);
    const kept = useRef(null);
    const top = useRef(null);
    const bottom = useRef(null);
    const project = status?.document?.projects?.find((entry) => entry.projectId === projectId) ?? null;
    const task = taskEntry(project, taskId);
    const factory = project ? factoryTitle(project) : projectId;

    useEffect(() => {
        let live = true;
        setState(EMPTY);
        setReady(false);
        const opening = anchor ? `anchor=${encodeURIComponent(anchor)}` : session ? `session=${encodeURIComponent(session)}${at ? `&at=${encodeURIComponent(at)}` : ''}` : 'tail=1';
        getJson(`${base}?${opening}&limit=${PAGE}`).then((body) => {
            if (!live) return;
            const offset = body.conversation?.paging?.offset ?? 0;
            scrollTarget.current = body.anchor?.found ? body.anchor.message : (anchor || session ? 'top' : 'bottom');
            setState(joined({ ...EMPTY, lo: offset, hi: offset, loading: false, target: body.anchor ?? null }, body, 'after'));
        }, (failure) => live && setState({ ...EMPTY, loading: false, error: failure.message }));
        return () => { live = false; };
    }, [base, anchor, session, at]);

    // Keep the reader's place when earlier messages are put above, and open at the target once.
    useLayoutEffect(() => {
        const root = document.documentElement;
        if (kept.current) {
            // The browser's own scroll anchoring may already have kept it; move only by what is left.
            const { anchor: held, top: before } = kept.current;
            kept.current = null;
            const element = held && document.getElementById(`message-${held}`);
            if (element) window.scrollBy(0, element.getBoundingClientRect().top - before);
            return;
        }
        const target = scrollTarget.current;
        if (!target) return;
        scrollTarget.current = null;
        if (target === 'bottom') window.scrollTo(0, root.scrollHeight);
        else if (target === 'top') window.scrollTo(0, 0);
        else document.getElementById(`message-${target}`)?.scrollIntoView({ block: 'center' });
        requestAnimationFrame(() => setReady(true));
    }, [state.messages]);

    const load = useCallback(async (side) => {
        const now = current.current;
        if (busy.current || now.loading) return;
        const offset = side === 'before' ? Math.max(0, now.lo - PAGE) : now.hi;
        const limit = side === 'before' ? now.lo - offset : PAGE;
        if (limit < 1) return;
        busy.current = true;
        try {
            const body = await getJson(`${base}?offset=${offset}&limit=${limit}`);
            if (side === 'before') {
                const shown = [...document.querySelectorAll('[data-anchor]')].find((element) => element.getBoundingClientRect().bottom > 0);
                kept.current = shown ? { anchor: shown.dataset.anchor, top: shown.getBoundingClientRect().top } : null;
            }
            setState((value) => joined(value, body, side));
        } catch (failure) {
            setState((value) => ({ ...value, error: failure.message }));
        } finally {
            busy.current = false;
        }
    }, [base]);
    const earlier = useCallback(() => load('before'), [load]);
    const later = useCallback(() => load('after'), [load]);
    const atEnd = state.total !== null && state.hi >= state.total;
    // A conversation that could not be read at all offers no paging.
    const failed = !state.loading && state.total === null;
    useNear(top, earlier, ready && state.lo > 0, state.lo);
    useNear(bottom, later, ready && !atEnd, state.hi);

    const target = state.target;
    return (
        <div className="space-y-4">
            <a href={backHref(route)} className="inline-flex items-center rounded-md border border-input bg-background px-4 py-2 text-xs font-semibold uppercase tracking-widest text-foreground shadow-sm hover:bg-muted focus:outline-none focus:ring-2 focus:ring-primary focus:ring-offset-2">{backHref(route) === paths.factory(projectId) ? `Back to ${factory}` : 'Back'}</a>
            <Card className="space-y-1 p-4">
                <h1 className="truncate text-lg font-semibold">{task?.title ?? `Task ${taskId}`}</h1>
                <p className="text-xs text-muted-foreground">{project ? <FactoryName project={project} /> : projectId} &middot; {taskId} - {failed ? 'not read' : state.total === null ? 'reading sessions...' : `messages ${state.messages.length ? `${state.lo + 1}-${state.hi}` : 0} of ${state.total} loaded`}</p>
            </Card>
            <SearchPanel projectId={projectId} taskId={taskId} from={route.from ?? paths.factory(projectId)} label="Search this conversation" />
            {target && !target.found && (
                <GapBanner tone="caution" title="The linked message was not found" testId="anchor-missing">
                    {target.error
                        ? `The whole conversation could not be read to find it (${target.error.message})`
                        : target.anchor ? `No message has the anchor ${target.anchor}` : `No message of session ${target.session} was found`}
                    {target.error ? '' : '. It may be in a session the index cannot read, or the link is out of date'}; the conversation opens at the start.
                </GapBanner>
            )}
            {state.error && <GapBanner tone="danger" title="The conversation could not be read">{state.error}</GapBanner>}
            <SessionNotices conversation={state.meta} />
            <Card as="div" className="p-2">
                <div ref={top} />
                {state.lo > 0 && <div className="p-2"><SecondaryButton onClick={earlier}>Load earlier</SecondaryButton></div>}
                {state.loading && <p className="p-2 text-sm text-muted-foreground">Reading sessions...</p>}
                {!state.loading && state.total === 0 && <p className="p-2 text-sm text-muted-foreground">No messages.</p>}
                <ol className="space-y-1">
                    {state.messages.map((message) => <MessageItem key={message.anchor} message={message} highlighted={target?.found && message.anchor === target.message} />)}
                </ol>
                <div ref={bottom} />
                {failed && <p className="p-2 text-sm text-muted-foreground" data-testid="conversation-unread">No messages could be read; see the error above.</p>}
                {!state.loading && !failed && (
                    <div className="flex items-center gap-2 p-2 text-xs text-muted-foreground">
                        {atEnd ? <span className="flex-1">End of the conversation.</span> : <span className="flex-1">More messages below.</span>}
                        <SecondaryButton onClick={later}>{atEnd ? 'Check for new messages' : 'Load later'}</SecondaryButton>
                    </div>
                )}
            </Card>
        </div>
    );
}
