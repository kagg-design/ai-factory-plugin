import { orphanNotice } from '../factories.js';
import Conversation from '../pages/Conversation.jsx';
import { OrphanedRecord } from '../pages/FactoryList.jsx';
import { conversationRoute } from '../routes.js';

// A task's orchestrator and worker conversation, opened at ?anchor= or an event's ?session=&at=, with a ?from= back link.
// A task of an old factory record shows the record's notice and reads nothing.
function TaskConversation({ live, params, query }) {
    const project = live.status?.document?.projects?.find((entry) => entry?.projectId === params.projectId) ?? null;
    if (orphanNotice(project)) return <OrphanedRecord project={project} status={live.status} />;
    return <Conversation route={conversationRoute(params, query)} status={live.status} />;
}

export const route = { name: 'conversation', pattern: '/factory/:projectId/task/:taskId/conversation', component: TaskConversation };