import { StrictMode, useEffect, useLayoutEffect, useMemo, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { Card, SecondaryButton } from './components/base.jsx';
import GapBanner from './components/GapBanner.jsx';
import Header from './components/Header.jsx';
import { pageTitle } from './factories.js';
import { inboxWaiting } from './inbox-view.js';
import { useInbox, useLiveConsole } from './live.js';
import { buildTable, matchRoute, paths, screenKey } from './routes.js';
import './styles/app.css';

// Every screen is a module in ./screens exporting `route`; see routes.js.
const TABLE = buildTable(Object.values(import.meta.glob('./screens/*.jsx', { eager: true })).map((module) => module.route).filter(Boolean));

function useHash() {
    const [hash, setHash] = useState(() => window.location.hash);
    useEffect(() => {
        const update = () => setHash(window.location.hash);
        window.addEventListener('hashchange', update);
        return () => window.removeEventListener('hashchange', update);
    }, []);
    return hash;
}

const navigate = (hash) => { window.location.hash = hash; };

// While the stream is down the page keeps what it last received, and says so.
function StaleNotice({ connection, lastMessageAt }) {
    if (connection === 'live' || lastMessageAt === null) return null;
    return (
        <GapBanner tone="caution" title="Not live: the page may be out of date" testId="stream-stale">
            The live stream is disconnected; the last update arrived at {new Date(lastMessageAt).toLocaleTimeString()}. Reconnecting...
        </GapBanner>
    );
}

function Unknown() {
    return (
        <Card className="space-y-3 p-4" data-testid="unknown-route">
            <p className="text-sm text-muted-foreground">This screen is not part of this console version.</p>
            <SecondaryButton onClick={() => navigate(paths.overview())}>Factories</SecondaryButton>
        </Card>
    );
}

function App() {
    const stream = useLiveConsole();
    const inbox = useInbox(stream);
    // Every screen reads the shared inbox from live.inbox.
    const live = { ...stream, inbox };
    const hash = useHash();
    const match = useMemo(() => matchRoute(TABLE, hash), [hash]);
    const Screen = match?.route.component ?? Unknown;
    const title = pageTitle(match?.route.name, match?.params, live.status?.document);
    useEffect(() => { document.title = title; }, [title]);
    // A new screen starts at its top, before it scrolls to an anchor of its own.
    const screen = screenKey(match);
    useLayoutEffect(() => { window.scrollTo(0, 0); }, [screen]);
    return (
        <div className="flex min-h-screen flex-col bg-app-background">
            <Header connection={live.connection} onHome={() => navigate(paths.overview())} onMetrics={() => navigate(paths.metrics())} metricsActive={match?.route.name.startsWith('metrics') ?? false}
                waiting={inboxWaiting(inbox.value) ?? 0} inbox={match?.route.name === 'inbox'} />
            <main className="mx-auto w-full max-w-3xl flex-1 space-y-4 px-4 py-4 pb-[max(1rem,env(safe-area-inset-bottom))] sm:px-6 sm:py-6">
                <StaleNotice connection={live.connection} lastMessageAt={live.lastMessageAt} />
                <Screen key={match?.route.name ?? 'unknown'} live={live} params={match?.params ?? {}} query={match?.query ?? {}} navigate={navigate} />
            </main>
        </div>
    );
}

createRoot(document.getElementById('root')).render(<StrictMode><App /></StrictMode>);
