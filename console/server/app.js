// The console's HTTP service: a small read-only JSON API, the server-sent
// event stream and the built interface. It listens on 127.0.0.1 only.

import { timingSafeEqual } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { assertLoopbackHost, CONSOLE_HOST } from './config.js';
import { isProjectId, isTaskId } from './contracts.js';
import { QUERY_MAX } from './conversation-store.js';
import { createIdentityMiddleware } from './identity.js';

const MAX_INT32 = 2_147_483_647;

const TYPES = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8', '.svg': 'image/svg+xml', '.json': 'application/json; charset=utf-8', '.md': 'text/markdown; charset=utf-8' };
const SECURITY_HEADERS = {
    'X-Content-Type-Options': 'nosniff',
    'Referrer-Policy': 'no-referrer',
    'X-Frame-Options': 'DENY',
    'Content-Security-Policy': "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
};

function send(response, status, body, headers = {}) {
    const text = typeof body === 'string' ? body : JSON.stringify(body);
    response.writeHead(status, { ...SECURITY_HEADERS, 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store', ...headers });
    response.end(text);
}

const notFound = (response, what = 'Not found.') => send(response, 404, { error: { kind: 'not-found', message: what } });

function pageNumber(value, fallback, min, max) {
    if (value === null) return fallback;
    if (!/^\d+$/.test(value)) return NaN;
    const number = Number(value);
    return number >= min && number <= max ? number : NaN;
}

const badRequest = (response, kind, message) => send(response, 400, { error: { kind, message } });
const SESSION_ID = /^[A-Za-z0-9][A-Za-z0-9._:-]{0,199}$/;
// An event time: ISO 8601 with seconds and a zone, as the event log writes it.
const EVENT_TIME = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?(Z|[+-]\d{2}:\d{2})$/;

// Which message a conversation request opens at: an anchor, an event's session
// and time, the last page, or none. A string is an error to answer with.
function conversationTarget(params) {
    const anchor = params.get('anchor');
    const session = params.get('session');
    const at = params.get('at');
    const tail = params.get('tail');
    if ([anchor, session, tail].filter((value) => value !== null).length > 1) return 'Give only one of anchor, session and tail.';
    if (anchor !== null && (anchor === '' || anchor.length > 300 || /[\0-\x1f\x7f]/.test(anchor))) return 'anchor must be 1 to 300 characters without control characters.';
    if (session !== null && !SESSION_ID.test(session)) return 'session must be a session ID of letters, digits, dots, colons, underscores and hyphens.';
    if (at !== null && (session === null || !EVENT_TIME.test(at) || Number.isNaN(Date.parse(at)))) return 'at must be an ISO 8601 time with seconds and a zone, such as 2026-12-01T10:00:00Z, and needs session.';
    if (tail !== null && tail !== '1') return 'tail must be 1.';
    if (anchor !== null) return { target: { anchor }, tail: false };
    if (session !== null) return { target: at === null ? { session } : { session, at }, tail: false };
    return { target: null, tail: tail === '1' };
}

function tokenMatches(expected, given) {
    if (!expected || typeof given !== 'string') return false;
    const a = Buffer.from(expected);
    const b = Buffer.from(given);
    return a.length === b.length && timingSafeEqual(a, b);
}

export function createConsoleApp({ port, host = CONSOLE_HOST, readModel, hub, staticDir, token = '', instanceId, version = null, identityResolvers, onConnection, tailscaleState = () => ({ configured: false }), onShutdown = () => {}, log = () => {} }) {
    assertLoopbackHost(host);
    const identify = createIdentityMiddleware({ port, resolvers: identityResolvers });
    const startedAt = new Date().toISOString();
    const root = staticDir ? path.resolve(staticDir) : null;

    async function api(request, response, url) {
        const parts = url.pathname.split('/').slice(2).map(decodeURIComponent);
        if (request.method === 'POST' && parts.join('/') === 'console/shutdown') {
            // Only this machine stops the console: a proxied identity never gets more rights than the local one.
            if (request.identity?.kind !== 'local' || !tokenMatches(token, request.headers['x-console-token'])) return send(response, 403, { error: { kind: 'forbidden', message: 'A valid console token is required.' } });
            send(response, 202, { stopping: true });
            return onShutdown();
        }
        if (request.method !== 'GET') return send(response, 405, { error: { kind: 'method', message: 'The console API is read-only.' } }, { Allow: 'GET' });
        if (parts[0] === 'health' && parts.length === 1) return send(response, 200, { ok: true, instanceId, pid: process.pid, port, host, startedAt, version, tailscale: tailscaleState() });
        if (parts[0] === 'stream' && parts.length === 1) return hub.subscribe(request, response);
        if (parts[0] === 'metrics' && parts.length === 1) return metrics(response, url, null);
        if (parts[0] !== 'factories') return notFound(response);
        if (parts.length === 1) return send(response, 200, await readModel.getOverview());
        const [, projectId, section, taskId, leaf] = parts;
        if (parts.length === 2) {
            const factory = await readModel.getFactory(projectId);
            return factory ? send(response, 200, factory) : notFound(response, `Factory '${projectId}' is not in the status document.`);
        }
        if (parts.length === 3 && section === 'metrics') {
            if (!isProjectId(projectId)) return send(response, 400, { error: { kind: 'project-id', message: 'A factory ID starts with a letter or digit and has only letters, digits, dots, underscores and hyphens.' } });
            return metrics(response, url, projectId);
        }
        if (section === 'search' && parts.length === 3) return search(response, url, projectId);
        if (section !== 'tasks' || !taskId || parts.length !== 5) return notFound(response);
        if (!isTaskId(taskId)) return send(response, 400, { error: { kind: 'task-id', message: 'A task ID starts with a letter or digit and has only letters, digits, dots, underscores and hyphens.' } });
        if (leaf === 'events') {
            const events = await readModel.getTaskEvents(projectId, taskId);
            return events ? send(response, 200, events) : notFound(response, `Factory '${projectId}' is not in the status document.`);
        }
        if (leaf === 'conversation') {
            // factory sessions parses both numbers as [int].
            const offset = pageNumber(url.searchParams.get('offset'), 0, 0, MAX_INT32);
            const limit = pageNumber(url.searchParams.get('limit'), 100, 1, 1000);
            if (Number.isNaN(offset) || Number.isNaN(limit)) return send(response, 400, { error: { kind: 'paging', message: 'offset must be from 0 to 2147483647 and limit from 1 to 1000.' } });
            const opening = conversationTarget(url.searchParams);
            if (typeof opening === 'string') return badRequest(response, 'target', opening);
            const conversation = await readModel.getConversation(projectId, taskId, { offset, limit, ...opening });
            if (conversation?.unknownTask) return notFound(response, `Task '${taskId}' is not in the status document of '${projectId}'.`);
            return conversation ? send(response, 200, conversation) : notFound(response, `Factory '${projectId}' is not in the status document.`);
        }
        return notFound(response);
    }

    // GET /api/metrics and /api/factories/<id>/metrics, ?weeks=1-26 (default 8).
    async function metrics(response, url, projectId) {
        const weeks = pageNumber(url.searchParams.get('weeks'), 8, 1, 26);
        if (Number.isNaN(weeks)) return send(response, 400, { error: { kind: 'weeks', message: 'weeks must be a whole number from 1 to 26.' } });
        const result = await readModel.getMetrics({ weeks, projectId });
        return result ? send(response, 200, result) : notFound(response, `Factory '${projectId}' is not in the status document.`);
    }

    // GET /api/factories/<projectId>/search?q=<text>[&taskId=<id>][&offset][&limit]
    async function search(response, url, projectId) {
        const query = url.searchParams.get('q');
        const length = query === null ? 0 : [...query].length;
        if (length < 1 || length > QUERY_MAX || !query.trim()) return badRequest(response, 'query', `q must be 1 to ${QUERY_MAX} characters of text.`);
        const taskId = url.searchParams.get('taskId');
        if (taskId !== null && !isTaskId(taskId)) return badRequest(response, 'task-id', 'A task ID starts with a letter or digit and has only letters, digits, dots, underscores and hyphens.');
        const offset = pageNumber(url.searchParams.get('offset'), 0, 0, 100_000);
        const limit = pageNumber(url.searchParams.get('limit'), 20, 1, 100);
        if (Number.isNaN(offset) || Number.isNaN(limit)) return badRequest(response, 'paging', 'offset must be from 0 to 100000 and limit from 1 to 100.');
        const found = await readModel.search(projectId, { query, taskId, offset, limit });
        if (!found) return notFound(response, `Factory '${projectId}' is not in the status document.`);
        if (found.unknownTask) return notFound(response, `Task '${taskId}' is not in the status document of '${projectId}'.`);
        return send(response, 200, found);
    }

    function serveStatic(request, response, url) {
        if (request.method !== 'GET' && request.method !== 'HEAD') return send(response, 405, { error: { kind: 'method', message: 'Method not allowed.' } }, { Allow: 'GET' });
        if (!root) return notFound(response);
        let relative = decodeURIComponent(url.pathname).replace(/^\/+/, '');
        let file = path.resolve(root, relative || 'index.html');
        if (file !== root && !file.startsWith(root + path.sep)) return notFound(response);
        // The interface routes in the URL hash; any other path that is not a file is the page itself.
        if (!fs.existsSync(file) || !fs.statSync(file).isFile()) {
            if (relative.startsWith('assets/')) return notFound(response);
            file = path.join(root, 'index.html');
            relative = 'index.html';
        }
        const type = TYPES[path.extname(file).toLowerCase()] ?? 'application/octet-stream';
        const cache = relative.startsWith('assets/') ? 'no-cache' : 'no-store';
        response.writeHead(200, { ...SECURITY_HEADERS, 'Content-Type': type, 'Cache-Control': cache });
        if (request.method === 'HEAD') return response.end();
        fs.createReadStream(file).on('error', () => response.destroy()).pipe(response);
    }

    const server = http.createServer(async (request, response) => {
        let who;
        try {
            who = await identify(request);
        } catch (error) {
            log(`identity check failed: ${error.stack ?? error}`);
            who = { ok: false, reason: 'identity-error' };
        }
        // The connection is closed after a refusal: a kept-alive connection
        // (a pooled proxy connection, an EventSource retry) starts over on a
        // new one instead of reusing whatever led to the refusal.
        if (!who.ok) return send(response, 403, { error: { kind: 'identity', message: `Request refused (${who.reason}).` } }, { Connection: 'close' });
        request.identity = who.identity;
        const url = new URL(who.url ?? request.url, `http://${CONSOLE_HOST}:${port}`);
        try {
            if (url.pathname === '/api' || url.pathname.startsWith('/api/')) await api(request, response, url);
            else serveStatic(request, response, url);
        } catch (error) {
            log(`request ${request.method} ${url.pathname} failed: ${error.stack ?? error}`);
            if (!response.headersSent) send(response, 500, { error: { kind: 'internal', message: error.message } });
            else response.destroy();
        }
    });
    if (onConnection) server.on('connection', onConnection);
    server.requestTimeout = 0;
    server.headersTimeout = 20_000;

    return {
        server,
        listen() {
            return new Promise((resolve, reject) => {
                server.once('error', reject);
                server.listen({ host: CONSOLE_HOST, port, exclusive: true }, () => {
                    server.off('error', reject);
                    const address = server.address();
                    if (address?.address !== CONSOLE_HOST) {
                        server.close();
                        return reject(new Error(`Console bound ${address?.address}; only ${CONSOLE_HOST} is allowed.`));
                    }
                    resolve(address);
                });
            });
        },
        close() {
            hub.close();
            return new Promise((resolve) => { server.close(() => resolve()); server.closeAllConnections?.(); });
        },
    };
}
