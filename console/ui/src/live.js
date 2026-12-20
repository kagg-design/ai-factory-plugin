import { useCallback, useEffect, useRef, useState } from 'react';
import { serialLoader } from './serial.js';

export async function getJson(path) {
    const response = await fetch(path, { headers: { Accept: 'application/json' } });
    const body = await response.json().catch(() => null);
    if (!response.ok) throw new Error(body?.error?.message ?? `HTTP ${response.status}`);
    return body;
}

const RETRY_MS = 3_000;
const RETRY_MAX_MS = 30_000;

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
            current.addEventListener('resync', () => { seen(); reload(); });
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
        connect();
        window.addEventListener('online', online);
        return () => {
            stopped = true;
            clearTimeout(timer);
            window.removeEventListener('online', online);
            source?.close();
        };
    }, [reload, notify]);

    const onEvents = useCallback((listener) => {
        listeners.current.add(listener);
        return () => listeners.current.delete(listener);
    }, []);

    return { status, loadError, connection, lastMessageAt, readStates, lastEvents, onEvents, reload };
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
