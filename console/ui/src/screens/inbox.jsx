import Inbox from '../pages/Inbox.jsx';

// Every open operator question and GO or MY CALL decision, optionally only ?task=<projectId>/<taskId>.
function OperatorInbox({ live, query }) {
    return <Inbox status={live.status} loadError={live.loadError} questionsVersion={live.questionsVersion} task={query.task || null} />;
}

export const route = { name: 'inbox', pattern: '/inbox', component: OperatorInbox };
