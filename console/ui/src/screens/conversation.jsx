import Conversation from '../pages/Conversation.jsx';
import { conversationRoute } from '../routes.js';

// A task's orchestrator and worker conversation, opened at ?anchor= or an event's ?session=&at=, with a ?from= back link.
function TaskConversation({ live, params, query }) {
    return <Conversation route={conversationRoute(params, query)} status={live.status} />;
}

export const route = { name: 'conversation', pattern: '/factory/:projectId/task/:taskId/conversation', component: TaskConversation };