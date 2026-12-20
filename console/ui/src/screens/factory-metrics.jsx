import Metrics from '../pages/Metrics.jsx';
import { paths } from '../routes.js';

// One factory's metrics by week.
function FactoryMetrics({ live, params, navigate }) {
    return <Metrics key={params.projectId} projectId={params.projectId} status={live.status} onOpen={(projectId) => navigate(paths.metrics(projectId))} onBack={() => navigate(paths.metrics())} />;
}

export const route = { name: 'metrics-factory', pattern: '/metrics/:projectId', component: FactoryMetrics };
