import Metrics from '../pages/Metrics.jsx';
import { paths } from '../routes.js';

// The current week of every factory against the baseline; a factory's weeks are factory-metrics.jsx.
function MachineMetrics({ live, navigate }) {
    return <Metrics projectId={null} status={live.status} onOpen={(projectId) => navigate(paths.metrics(projectId))} onBack={() => navigate(paths.metrics())} />;
}

export const route = { name: 'metrics', pattern: '/metrics', component: MachineMetrics };
