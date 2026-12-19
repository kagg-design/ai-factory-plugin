import { StrictMode, useEffect, useState } from 'react';
import { createRoot } from 'react-dom/client';
import Header from './components/Header.jsx';
import { useLiveConsole } from './live.js';
import FactoryDetail from './pages/FactoryDetail.jsx';
import FactoryList from './pages/FactoryList.jsx';
import './styles/app.css';

// Routes live in the hash (#/factory/<id>), so the service serves one page for every path.
function useRoute() {
    const read = () => {
        const match = /^#\/factory\/([^/]+)$/.exec(window.location.hash);
        return match ? { projectId: decodeURIComponent(match[1]) } : { projectId: null };
    };
    const [route, setRoute] = useState(read);
    useEffect(() => {
        const update = () => setRoute(read());
        window.addEventListener('hashchange', update);
        return () => window.removeEventListener('hashchange', update);
    }, []);
    return route;
}

function App() {
    const live = useLiveConsole();
    const route = useRoute();
    const [eventsVersion, setEventsVersion] = useState(0);
    const { onEvents } = live;
    useEffect(() => onEvents((change) => {
        if (change.projectId === route.projectId) setEventsVersion((value) => value + 1);
    }), [onEvents, route.projectId]);
    const go = (projectId) => { window.location.hash = projectId ? `#/factory/${encodeURIComponent(projectId)}` : '#/'; };

    return (
        <div className="flex min-h-screen flex-col bg-app-background">
            <Header connection={live.connection} onHome={() => go(null)} />
            <main className="mx-auto w-full max-w-3xl flex-1 px-4 py-4 pb-[max(1rem,env(safe-area-inset-bottom))] sm:px-6 sm:py-6">
                {route.projectId
                    ? <FactoryDetail projectId={route.projectId} status={live.status} readState={live.readStates[route.projectId]} eventsVersion={eventsVersion} onBack={() => go(null)} />
                    : <FactoryList status={live.status} loadError={live.loadError} readStates={live.readStates} onOpen={go} />}
            </main>
        </div>
    );
}

createRoot(document.getElementById('root')).render(<StrictMode><App /></StrictMode>);
