import { useCallback, useEffect, useRef, useState } from 'react';

export async function getJson(path) {
    const response = await fetch(path, { headers: { Accept: 'application/json' } });
    const body = await response.json().catch(() => null);
    if (!response.ok) throw new Error(body?.error?.message ?? `HTTP ${response.status}`);
    return body;
}

// The machine snapshot from /api/factories, kept current by /api/stream. The browser's
// EventSource reconnects by itself and sends Last-Event-ID; a `resync` from the server
// (another console run, or a gap larger than its buffer) reloads the snapshot.
export function useLiveConsole() {
    const [status, setStatus] = useState(null);
    const [loadError, setLoadError] = useState(null);
    const [connection, setConnection] = useState('connecting');
    const [readStates, setReadStates] = useState({});
    const [recentEvents, setRecentEvents] = useState({});
    const listeners = useRef(new Set());

    const reload = useCallback(async () => {
        try {
            setStatus(await getJson('/api/factories'));
            setLoadError(null);
        } catch (error) {
            setLoadError(error.message);
        }
    }, []);

    useEffect(() => {
        reload();
        const source = new EventSource('/api/stream');
        source.onopen = () => setConnection('live');
        source.onerror = () => setConnection(source.readyState === EventSource.CLOSED ? 'offline' : 'connecting');
        source.addEventListener('status', (message) => setStatus(JSON.parse(message.data)));
        source.addEventListener('resync', () => reload());
        source.addEventListener('events', (message) => {
            const change = JSON.parse(message.data);
            setReadStates((current) => ({ ...current, [change.projectId]: change.readState }));
            if (change.events.length) {
                setRecentEvents((current) => ({ ...current, [change.projectId]: [...(current[change.projectId] ?? []), ...change.events].slice(-50) }));
            }
            for (const listener of listeners.current) listener(change);
        });
        return () => source.close();
    }, [reload]);

    const onEvents = useCallback((listener) => {
        listeners.current.add(listener);
        return () => listeners.current.delete(listener);
    }, []);

    return { status, loadError, connection, readStates, recentEvents, onEvents, reload };
}
