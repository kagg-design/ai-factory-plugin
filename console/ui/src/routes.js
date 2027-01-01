// Hash routes. A screen registers itself as one module in ./screens that exports
// `route = { name, pattern, component }`; main.jsx collects them, so adding a
// screen never edits another screen's line. A pattern is literal segments and
// `:name` parameters: '/factory/:projectId/task/:taskId/conversation'.

export function compileRoute({ name, pattern, component }) {
    if (typeof name !== 'string' || !name || typeof pattern !== 'string' || !pattern.startsWith('/')) {
        throw new Error(`A route needs a name and a pattern that starts with '/': ${JSON.stringify({ name, pattern })}.`);
    }
    const segments = pattern.split('/').filter(Boolean);
    return { name, pattern, component, segments, literals: segments.filter((segment) => !segment.startsWith(':')).length };
}

// Literal segments win over parameters, so '/factory/:id' never takes '/factory/x/task/y/conversation'.
// Two patterns that differ only in parameter names ('/factory/:a', '/factory/:b') match the
// same hashes, so they are the same route.
export function buildTable(routes) {
    const table = routes.map(compileRoute).sort((a, b) => b.literals - a.literals || a.segments.length - b.segments.length);
    const seen = new Map();
    for (const route of table) {
        const shape = '/' + route.segments.map((segment) => (segment.startsWith(':') ? ':' : segment)).join('/');
        if (seen.has(shape)) throw new Error(`Two screens register the route '${route.pattern}'${seen.get(shape) === route.pattern ? '' : ` (also '${seen.get(shape)}')`}.`);
        seen.set(shape, route.pattern);
    }
    return table;
}

function decode(segment) {
    try { return decodeURIComponent(segment); } catch { return null; }
}

// { route, params, query } for a location hash, or null when no screen has it.
export function matchRoute(table, hash) {
    const text = String(hash ?? '').replace(/^#/, '') || '/';
    const mark = text.indexOf('?');
    const pathPart = mark < 0 ? text : text.slice(0, mark);
    const query = Object.fromEntries(new URLSearchParams(mark < 0 ? '' : text.slice(mark + 1)));
    const parts = pathPart.split('/').filter(Boolean).map(decode);
    if (parts.some((part) => part === null || part === '')) return null;
    for (const route of table) {
        if (route.segments.length !== parts.length) continue;
        const params = {};
        const matched = route.segments.every((segment, index) => {
            if (segment.startsWith(':')) { params[segment.slice(1)] = parts[index]; return true; }
            return segment === parts[index];
        });
        if (matched) return { route, params, query };
    }
    return null;
}

// Names the screen a match shows: a query change (an anchor, a selected task)
// stays on the same screen.
export const screenKey = (match) => JSON.stringify([match?.route.name ?? null, match?.params ?? {}]);

const id = (value) => encodeURIComponent(String(value));

const FROM_MAX = 2000;

// A back link is accepted only as an in-app hash route: it starts with '#/',
// and has no '//', backslash, white space or control character, so it can
// name no scheme or host.
export function safeFrom(value) {
    if (typeof value !== 'string' || value.length > FROM_MAX || !value.startsWith('#/')) return null;
    if (value.includes('//') || value.includes('\\') || /[\s\x00-\x1f\x7f]/.test(value)) return null;
    return value;
}

// The conversation opens at anchor=<anchor>, or at an event's session=<id>&at=<time>;
// from=<route> is its back link. Other screens, such as the inbox, link to it
// with anchor and from: keep those names stable.
function conversationQuery({ anchor = null, session = null, at = null, from = null } = {}) {
    const params = new URLSearchParams();
    if (anchor) params.set('anchor', anchor);
    else if (session) { params.set('session', session); if (at) params.set('at', at); }
    const back = safeFrom(from);
    if (back) params.set('from', back);
    const query = params.toString();
    return query ? `?${query}` : '';
}

// The links every screen may use, also to screens other tasks register.
export const paths = {
    overview: () => '#/',
    factory: (projectId) => `#/factory/${id(projectId)}`,
    conversation: (projectId, taskId, opening) => `#/factory/${id(projectId)}/task/${id(taskId)}/conversation${conversationQuery(opening)}`,
    inbox: (projectId, taskId) => (projectId && taskId ? `#/inbox?task=${id(projectId)}/${id(taskId)}` : '#/inbox'),
    metrics: (projectId) => (projectId ? `#/metrics/${id(projectId)}` : '#/metrics'),
    // The pairing page without its one-time code, which leaves the address bar at once.
    pair: () => '#/pair',
};

// What the conversation screen opens, from its matched params and query.
export function conversationRoute(params = {}, query = {}) {
    return {
        projectId: params.projectId, taskId: params.taskId,
        anchor: query.anchor || null, session: query.session || null, at: query.at || null,
        from: safeFrom(query.from),
    };
}

// Where the back link of a conversation goes: 'from' when it is safe, else the task's factory screen.
export const backHref = (route) => safeFrom(route.from) ?? paths.factory(route.projectId);
