import { useEventsVersion } from '../live.js';
import FactoryDetail from '../pages/FactoryDetail.jsx';
import { paths } from '../routes.js';

function Factory({ live, params, navigate }) {
    const eventsVersion = useEventsVersion(live, params.projectId);
    return <FactoryDetail key={params.projectId} projectId={params.projectId} status={live.status} readState={live.readStates[params.projectId]} inbox={live.inbox?.value ?? null} eventsVersion={eventsVersion} onBack={() => navigate(paths.overview())} onMetrics={() => navigate(paths.metrics(params.projectId))} />;
}

export const route = { name: 'factory', pattern: '/factory/:projectId', component: Factory };
