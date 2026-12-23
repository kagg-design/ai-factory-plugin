import Inbox from '../pages/Inbox.jsx';

// Every open operator question, GO or MY CALL decision and other operator item, optionally only ?task=<projectId>/<taskId>.
function OperatorInbox({ live, query }) {
    return <Inbox status={live.status} loadError={live.loadError} inbox={live.inbox} task={query.task || null} />;
}

export const route = { name: 'inbox', pattern: '/inbox', component: OperatorInbox };
