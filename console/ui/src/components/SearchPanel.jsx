import { useEffect, useState } from 'react';
import { localTime, speakerOf } from './MessageItem.jsx';
import { PrimaryButton, SecondaryButton } from './base.jsx';
import GapBanner from './GapBanner.jsx';
import { getJson } from '../live.js';
import { paths } from '../routes.js';

const LIMIT = 20;
const QUERY_MAX = 200;
// Asking again is cheap (the server's search job neither reconciles nor reads
// again), yet the wait still grows: 2 s, 3 s, 4.5 s ... up to 15 s, about two
// minutes in all.
const POLL_MS = 2000;
const POLL_MAX_MS = 15000;
const POLLS = 12;
const pollDelay = (poll) => Math.min(POLL_MAX_MS, Math.round(POLL_MS * 1.5 ** poll));

// The query marked in a snippet: the same case-insensitive literal match as the server.
function Marked({ text, query }) {
    const lower = text.toLowerCase();
    const needle = query.toLowerCase();
    if (!needle || lower.length !== text.length) return text;
    const parts = [];
    let from = 0;
    for (let at = lower.indexOf(needle); at >= 0; at = lower.indexOf(needle, from)) {
        parts.push(text.slice(from, at), <mark key={at} className="rounded bg-caution-surface px-0.5 text-foreground">{text.slice(at, at + needle.length)}</mark>);
        from = at + needle.length;
    }
    parts.push(text.slice(from));
    return parts;
}

// Which conversations a factory search read: its unfinished tasks and the most recently finished ones.
function SearchedTasks({ tasks }) {
    if (!tasks.length) return <p className="text-xs text-muted-foreground" data-testid="searched-tasks">The factory has no task conversation to search.</p>;
    const finished = tasks.filter((task) => task.finished).length;
    return (
        <details className="text-xs text-muted-foreground" data-testid="searched-tasks">
            <summary className="cursor-pointer select-none">
                Searched {tasks.length} task{tasks.length === 1 ? '' : 's'}: {tasks.length - finished} unfinished, {finished} recently finished.
            </summary>
            <ul className="mt-1 space-y-0.5 ps-4">
                {tasks.map((task) => <li key={task.taskId} className="break-words"><span className="font-mono">{task.taskId}</span>{task.title ? ` \u00B7 ${task.title}` : ''}{task.state === 'searched' ? '' : ` (${task.state})`}</li>)}
            </ul>
        </details>
    );
}

// Search in one task's conversation (taskId) or in every task of a factory.
// The server reads whole conversations; a search that is still reading some
// tasks is asked again until they are done.
export default function SearchPanel({ projectId, taskId = null, from, label }) {
    const [text, setText] = useState('');
    const [search, setSearch] = useState(null);
    const [answer, setAnswer] = useState(null);
    const [error, setError] = useState(null);
    const [poll, setPoll] = useState(0);

    useEffect(() => {
        if (!search) return undefined;
        let live = true;
        const params = new URLSearchParams({ q: search.query, offset: String(search.offset), limit: String(LIMIT) });
        if (taskId) params.set('taskId', taskId);
        getJson(`/api/factories/${encodeURIComponent(projectId)}/search?${params}`).then((body) => {
            if (!live) return;
            setAnswer(body);
            setError(null);
        }, (failure) => live && setError(failure.message));
        return () => { live = false; };
    }, [projectId, taskId, search, poll]);

    useEffect(() => {
        if (!answer || answer.complete || poll >= POLLS) return undefined;
        const timer = setTimeout(() => setPoll((value) => value + 1), pollDelay(poll));
        return () => clearTimeout(timer);
    }, [answer, poll]);

    const submit = (event) => {
        event.preventDefault();
        if (!text.trim()) return;
        setAnswer(null);
        setPoll(0);
        setSearch({ query: text, offset: 0 });
    };
    const page = (offset) => { setPoll(0); setSearch({ ...search, offset }); };
    const pending = (answer?.tasks ?? []).filter((task) => task.state === 'pending');
    const failed = (answer?.tasks ?? []).filter((task) => task.state === 'error');
    const truncated = (answer?.tasks ?? []).filter((task) => task.truncated);
    const paging = answer?.paging;

    return (
        <section className="space-y-2" aria-label={label}>
            <form role="search" onSubmit={submit} className="flex gap-2">
                <input type="search" value={text} onChange={(event) => setText(event.target.value)} maxLength={QUERY_MAX} placeholder={label} aria-label={label}
                    className="min-w-0 flex-1 rounded-md border-input bg-background text-sm text-foreground shadow-sm focus:border-primary focus:ring-primary" />
                <PrimaryButton type="submit" disabled={!text.trim()}>Search</PrimaryButton>
            </form>
            {error && <GapBanner tone="danger" title="The search failed">{error}</GapBanner>}
            {answer?.error && <GapBanner tone="danger" title="The search could not read sessions">{answer.error.message}</GapBanner>}
            {pending.length > 0 && <GapBanner tone="info" title="Still reading conversations" items={pending.map((task) => task.taskId)}>{poll >= POLLS ? 'The reads took too long; search again later.' : 'Results update when these reads finish.'}</GapBanner>}
            {failed.length > 0 && <GapBanner tone="danger" title="Some conversations could not be searched" items={failed.map((task) => `${task.taskId}: ${task.error?.message}`)} />}
            {truncated.length > 0 && <GapBanner tone="caution" title="Only the first messages were searched" items={truncated.map((task) => `${task.taskId}: ${task.messages} messages`)} />}
            {answer && !answer.error && !taskId && <SearchedTasks tasks={answer.tasks ?? []} />}
            {answer && !answer.error && (
                <div className="space-y-1">
                    <p className="text-xs text-muted-foreground">
                        {paging.total === 0 ? 'No matches.' : `Matches ${paging.offset + 1}-${paging.offset + paging.returned} of ${paging.total}`}
                    </p>
                    <ul className="divide-y divide-border rounded-lg bg-card shadow-card">
                        {answer.results.map((result) => (
                            <li key={`${result.taskId}:${result.anchor}`}>
                                <a href={paths.conversation(projectId, result.taskId, { anchor: result.anchor, from })} className="block px-3 py-2 hover:bg-muted">
                                    <span className="flex flex-wrap gap-x-2 text-xs text-muted-foreground">
                                        {!taskId && <span className="font-medium text-foreground">{result.taskId}</span>}
                                        <span>{speakerOf({ role: result.role, sessionRole: result.sessionRole, text: result.field === 'text' ? 'text' : '', tools: result.field === 'tool' ? [{}] : [] })}</span>
                                        <span>{localTime(result.timestamp)}</span>
                                    </span>
                                    <span className="block break-words text-sm"><Marked text={result.snippet} query={answer.query} /></span>
                                </a>
                            </li>
                        ))}
                    </ul>
                    {(paging.offset > 0 || paging.nextOffset !== null) && (
                        <div className="flex gap-2">
                            <SecondaryButton disabled={paging.offset === 0} onClick={() => page(Math.max(0, paging.offset - LIMIT))}>Previous</SecondaryButton>
                            <SecondaryButton disabled={paging.nextOffset === null} onClick={() => page(paging.nextOffset)}>Next</SecondaryButton>
                        </div>
                    )}
                </div>
            )}
        </section>
    );
}
