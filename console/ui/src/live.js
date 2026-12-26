import { useCallback, useEffect, useRef, useState, useSyncExternalStore } from 'react';
import { inboxKey } from './inbox-view.js';
import { forgetRefused, readStored, STORED, writeStored } from './pairing-store.js';
import { serialLoader } from './serial.js';

export async function getJson(path) {
    const response = await fetch(path, { headers: { Accept: 'application/json' } });
    const body = await response.json().catch(() => null);
    if (!response.ok) throw new Error(body?.error?.message ?? `HTTP ${response.status}`);
    return body;
}

const RETRY_MS = 3_000;
const RETRY_MAX_MS = 30_000;

// Writes come only from a page paired with `factory console pair`
// (docs/dev/CONSOLE.md). The paired cookie is HttpOnly. The console gives the
// write token only in its answer to the pairing code, never for the cookie
// alone (a page on another 127.0.0.1 port gets the cookie too), so the page
// keeps it in this origin's localStorage with the console start it belongs to.
// state: 'unknown' until the first check, then 'paired' or 'unpaired'.
const pairing = { state: 'unknown', token: null, exchanged: 0, listeners: new Set() };
const exchanges = new Map();
export const UNPAIRED = "This browser is not paired with the console. On the laptop, run 'factory console pair' (or 'factory console pair --phone' for your phone) in PowerShell and open the link it prints.";

function storage() {
    try { return window.localStorage; } catch { return null; }
}
const stored = () => readStored(storage());
const store = (value) => writeStored(storage(), value);

function setPairing(state, token = null) {
    pairing.state = state;
    pairing.token = token;
    for (const listener of pairing.listeners) listener();
}

// The console refused the token `refused`. Another tab may have paired since and stored
// a newer token: that one is kept and checked instead of being wiped.
function unpair(refused) {
    const newer = forgetRefused(storage(), refused);
    if (newer) {
        if (pairing.token === refused) setPairing('unknown');
        readPairing().catch(() => {});
        return;
    }
    if (!pairing.token || pairing.token === refused) setPairing('unpaired');
}

async function postRaw(path, body, token = null) {
    const headers = { Accept: 'application/json', 'Content-Type': 'application/json', ...(token ? { 'X-Console-Write-Token': token } : {}) };
    const response = await fetch(path, { method: 'POST', credentials: 'same-origin', headers, body: JSON.stringify(body) });
    return { response, result: await response.json().catch(() => null) };
}

const failure = (response, result) => Object.assign(new Error(result?.error?.message ?? `HTTP ${response.status}`), { kind: result?.error?.kind ?? null, status: response.status });

// Asks the console whether the token this page kept still pairs it; a
// restarted console, an expired session or a token from another start does not.
export async function readPairing() {
    const kept = stored();
    if (!kept) { setPairing('unpaired'); return pairing.state; }
    const before = pairing.exchanged;
    const { response, result } = await postRaw('/api/console/session', {}, kept.token);
    // A pairing that finished while this read ran is newer than its answer.
    if (pairing.exchanged !== before) return pairing.state;
    if (response.ok && result?.paired && result.instanceId === kept.instanceId) setPairing('paired', kept.token);
    else if (response.ok || response.status === 401 || response.status === 403) unpair(kept.token);
    else throw failure(response, result);
    return pairing.state;
}

// Exchanges a code from #/pair once, also when React runs the effect twice.
export function pairWith(code) {
    if (!exchanges.has(code)) {
        exchanges.set(code, postRaw('/api/console/pair', { code }).then(({ response, result }) => {
            if (!response.ok || !result?.writeToken) throw failure(response, result);
            pairing.exchanged++;
            store({ token: result.writeToken, instanceId: String(result.instanceId ?? '') });
            setPairing('paired', result.writeToken);
        }));
    }
    return exchanges.get(code);
}

export function usePairing() {
    const subscribe = useCallback((listener) => { pairing.listeners.add(listener); return () => pairing.listeners.delete(listener); }, []);
    return useSyncExternalStore(subscribe, () => pairing.state);
}

// A write: the paired cookie, its write token in a header and a JSON body.
export async function postJson(path, body) {
    if (!pairing.token) await readPairing();
    if (!pairing.token) throw Object.assign(new Error(UNPAIRED), { kind: 'unpaired', status: 401 });
    const token = pairing.token;
    const { response, result } = await postRaw(path, body, token);
    if (response.status === 401 || (response.status === 403 && result?.error?.kind === 'token')) unpair(token);
    if (!response.ok) throw failure(response, result);
    return result;
}

// The machine snapshot from /api/factories, kept current by /api/stream. The browser's
// EventSource reconnects by itself and sends Last-Event-ID; a `resync` from the server
// (another console run, or a gap larger than its buffer) reloads the snapshot. A stream
// the browser gave up on (CLOSED) is opened again here with a growing delay, and the
// snapshot is reloaded then, because a new EventSource has no Last-Event-ID.
export function useLiveConsole() {
    const [status, setStatus] = useState(null);
    const [loadError, setLoadError] = useState(null);
    const [connection, setConnection] = useState('connecting');
    const [lastMessageAt, setLastMessageAt] = useState(null);
    const [readStates, setReadStates] = useState({});
    const [lastEvents, setLastEvents] = useState({});
    const [questionsVersion, setQuestionsVersion] = useState(0);
    const listeners = useRef(new Set());

    const notify = useCallback((change) => { for (const listener of listeners.current) listener(change); }, []);
    const reload = useCallback(async () => {
        try {
            const { lastEvents: seeded = {}, ...snapshot } = await getJson('/api/factories');
            setStatus(snapshot);
            setLastEvents((current) => ({ ...current, ...seeded }));
            setLoadError(null);
            setLastMessageAt(Date.now());
        } catch (error) {
            setLoadError(error.message);
        }
        notify({ projectId: null, resync: true, events: [] });
    }, [notify]);

    useEffect(() => {
        let source = null;
        let timer = null;
        let attempt = 0;
        let opened = false;
        let stopped = false;
        const seen = () => setLastMessageAt(Date.now());
        const connect = () => {
            clearTimeout(timer);
            source?.close();
            const current = new EventSource('/api/stream');
            source = current;
            let first = true;
            current.onopen = () => {
                setConnection('live');
                seen();
                attempt = 0;
                if (first && opened) reload();
                first = false;
                opened = true;
            };
            current.onerror = () => {
                setConnection(opened ? 'offline' : 'connecting');
                if (current.readyState !== EventSource.CLOSED || stopped) return;
                timer = setTimeout(connect, Math.min(RETRY_MAX_MS, RETRY_MS * 2 ** attempt++));
            };
            current.addEventListener('hello', seen);
            current.addEventListener('status', (message) => { seen(); setStatus(JSON.parse(message.data)); });
            // Another console run also forgot this page's pairing.
            current.addEventListener('resync', () => { seen(); reload(); setQuestionsVersion((value) => value + 1); readPairing().catch(() => {}); });
            // A question record was asked, merged, answered or withdrawn, or its task moved.
            current.addEventListener('questions', () => { seen(); setQuestionsVersion((value) => value + 1); });
            current.addEventListener('events', (message) => {
                seen();
                const change = JSON.parse(message.data);
                setReadStates((states) => ({ ...states, [change.projectId]: change.readState }));
                if ('lastEvent' in change) setLastEvents((current) => ({ ...current, [change.projectId]: change.lastEvent }));
                notify(change);
            });
        };
        const online = () => { if (!source || source.readyState === EventSource.CLOSED) connect(); };
        reload();
        readPairing().catch(() => {});
        // Another tab of this console paired or lost its pairing.
        const onStorage = (change) => { if (change.key === STORED || change.key === null) readPairing().catch(() => {}); };
        // A suspended tab may have missed the storage event. Verify a new
        // token with the service before enabling any controls in this tab.
        const onVisible = () => {
            if (document.hidden) return;
            const kept = stored();
            if (kept && kept.token !== pairing.token) readPairing().catch(() => {});
        };
        window.addEventListener('storage', onStorage);
        document.addEventListener('visibilitychange', onVisible);
        connect();
        window.addEventListener('online', online);
        return () => {
            stopped = true;
            clearTimeout(timer);
            window.removeEventListener('online', online);
            window.removeEventListener('storage', onStorage);
            document.removeEventListener('visibilitychange', onVisible);
            source?.close();
        };
    }, [reload, notify]);

    const onEvents = useCallback((listener) => {
        listeners.current.add(listener);
        return () => listeners.current.delete(listener);
    }, []);

    return { status, loadError, connection, lastMessageAt, readStates, lastEvents, questionsVersion, onEvents, reload };
}

// /api/inbox, read once for every screen and again when a question changes on
// the stream or a decision or operator item changes in the status: the header
// badge, the inbox and the factory screen's task links show the same read.
// { value, error, reload }; a failed read keeps the last value.
export function useInbox(live) {
    const [state, setState] = useState({ value: null, error: null });
    const reload = useCallback(() => getJson('/api/inbox').then((value) => setState({ value, error: null }),
        (failure) => setState((current) => ({ ...current, error: failure.message }))), []);
    const key = inboxKey(live.status);
    useEffect(() => {
        const timer = setTimeout(reload, 150);
        return () => clearTimeout(timer);
    }, [reload, key, live.questionsVersion]);
    return { ...state, reload };
}

// A counter that changes when the factory's event log changed or the snapshot was reloaded:
// a screen refetches what it shows from the API when it changes.
export function useEventsVersion(live, projectId) {
    const [version, setVersion] = useState(0);
    const { onEvents } = live;
    useEffect(() => onEvents((change) => {
        if (change.resync || change.projectId === projectId) setVersion((value) => value + 1);
    }), [onEvents, projectId]);
    return version;
}

// The JSON at `path`, read again whenever `refreshKey` changes, through serialLoader.
// A value is returned only for the path it was read from; a failed read keeps the
// last value of that path and reports the error.
export function useRefetched(path, refreshKey) {
    const [state, setState] = useState({ path: null, value: null, error: null });
    const [load] = useState(() => serialLoader(getJson, (current, result) => setState((previous) => ({
        path: current,
        value: 'value' in result ? result.value : previous.path === current ? previous.value : null,
        error: result.error ?? null,
    }))));
    useEffect(() => { load(path); }, [load, path, refreshKey]);
    const own = state.path === path;
    return { value: own ? state.value : null, error: own ? state.error : null };
}

// The current time, refreshed on an interval, so ages on a screen keep moving.
export function useNow(intervalMs = 15_000) {
    const [now, setNow] = useState(() => Date.now());
    useEffect(() => {
        const timer = setInterval(() => setNow(Date.now()), intervalMs);
        return () => clearInterval(timer);
    }, [intervalMs]);
    return now;
}
