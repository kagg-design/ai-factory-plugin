import FactoryList from '../pages/FactoryList.jsx';
import { paths } from '../routes.js';

function Overview({ live, navigate }) {
    return <FactoryList status={live.status} loadError={live.loadError} readStates={live.readStates} lastEvents={live.lastEvents} onOpen={(projectId) => navigate(paths.factory(projectId))} />;
}

export const route = { name: 'overview', pattern: '/', component: Overview };
