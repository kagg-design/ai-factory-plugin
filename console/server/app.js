// The console's HTTP service: a small JSON API, the server-sent event stream
// and the built interface. It listens on 127.0.0.1 only. Browser writes
// (including launcher actions) come only from a page paired with
// `factory console pair`: the paired cookie, the write token header, the
// page's Origin and a JSON body; see docs/dev/CONSOLE.md.

import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { createActions } from './actions.js';
import { isRecordId, WRITE_BODY_LIMIT } from './answers.js';
import { assertLoopbackHost, CONSOLE_HOST } from './config.js';
import { isProjectId, isTaskId, TASK_ID_RULE } from './contracts.js';
import { QUERY_MAX } from './conversation-store.js';
import { browserWriteReason, canWrite, createIdentityMiddleware, writeOrigins } from './identity.js';
import { createPairing, PAIRING_TTL_MS, PHONE_PAIRING_TTL_MS, sameSecret } from './pairing.js';

const MAX_INT32 = 2_147_483_647;
// The page's icon, also for the /favicon.ico a browser asks for by itself. It
// lives here because the public mirror ships no image files.
export const ICON = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect width="32" height="32" rx="7" fill="#184eba"/><path d="M8 25V12l6 4v-4l6 4V7h4v18z" fill="#ffffff"/></svg>';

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
// A route below an old factory record (docs/status-json.md): nothing of it is read.
const orphanedRecord = (response, projectId, what = 'nothing of it is read') => send(response, 404,
    { error: { kind: 'orphaned', message: `Factory '${projectId}' is an old factory record without a repository; ${what}.` } });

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

const JSON_TYPE = /^application\/json\s*(;\s*charset=utf-8\s*)?$/i;
const refusal = (status, kind, message) => ({ refusal: { status, body: { error: { kind, message } } } });

// At most `limit` bytes of UTF-8 JSON. A larger body is refused unread.
function readJsonBody(request, limit = WRITE_BODY_LIMIT) {
    return new Promise((resolve) => {
        const tooLarge = () => refusal(413, 'body-size', `The request body is larger than ${limit} bytes.`);
        const declared = Number(request.headers['content-length']);
        if (Number.isFinite(declared) && declared > limit) { request.resume(); return resolve(tooLarge()); }
        const chunks = [];
        let size = 0;
        let settled = false;
        const settle = (value) => { if (!settled) { settled = true; resolve(value); } };
        request.on('data', (chunk) => {
            if (settled) return;
            size += chunk.length;
            if (size > limit) { chunks.length = 0; return settle(tooLarge()); }
            chunks.push(chunk);
        });
        request.on('error', () => settle(refusal(400, 'body', 'The request body could not be read.')));
        request.on('end', () => {
            try {
                const text = new TextDecoder('utf-8', { fatal: true }).decode(Buffer.concat(chunks));
                settle({ value: JSON.parse(text) });
            } catch {
                settle(refusal(400, 'body', 'The request body is not UTF-8 JSON.'));
            }
        });
    });
}

const UNPAIRED = "This browser is not paired with the console. Run 'factory console pair' in PowerShell and open the link it prints.";
const UNPAIRED_PHONE = "This phone is not paired with the console. Run 'factory console pair --phone' in PowerShell on the laptop and open the link it prints on this phone.";
const PAIRING_BODY_LIMIT = 1024;
const unpairedMessage = (identity) => (identity?.kind === 'tailscale' ? UNPAIRED_PHONE : UNPAIRED);

// token: the shutdown token from console.json, which also asks for a pairing code.
// writeIdentity: which request identities may write (identity.js canWrite).
// phone: { ownerLogin, host } of tailscale.json when phone access is on, else null.
export function createConsoleApp({ port, host = CONSOLE_HOST, readModel, hub, staticDir, token = '', actions = null, launchers = null, instanceId, version = null, identityResolvers,
    onConnection, tailscaleState = () => ({ configured: false }), phone = null, writeIdentity = (identity) => canWrite(identity, phone), pairingTtlMs = PAIRING_TTL_MS, phonePairingTtlMs = PHONE_PAIRING_TTL_MS, sessionIdleMs, sessionMaxAgeMs, now = Date.now, onShutdown = () => {}, log = () => {} }) {
    assertLoopbackHost(host);
    const act = actions ?? createActions({ readModel, sources: readModel.sources, log });
    const identify = createIdentityMiddleware({ port, resolvers: identityResolvers });
    const pairing = createPairing({ port, now, ttlMs: pairingTtlMs, idleMs: sessionIdleMs, maxAgeMs: sessionMaxAgeMs });
    const startedAt = new Date().toISOString();
    const root = staticDir ? path.resolve(staticDir) : null;

    // The checks every browser write passes before its body is read: an identity
    // that may write, the console's own page, and (unless pairing) the paired
    // cookie with its write token. Returns a refusal { status, body } or { session }.
    function writeGate(request, { paired = true } = {}) {
        const fail = (status, kind, message) => ({ status, body: { error: { kind, message } } });
        if (!writeIdentity(request.identity)) return fail(403, 'identity', 'This identity cannot write to the console.');
        const browser = browserWriteReason(request.headers, writeOrigins(port, request.identity, phone));
        if (browser) return fail(403, 'browser-required', `Writes come only from the console page in a browser (${browser}).`);
        if (!paired) return {};
        const { session, reason } = pairing.authorize(request, request.headers['x-console-write-token']);
        if (reason === 'unpaired') return fail(401, 'unpaired', unpairedMessage(request.identity));
        if (reason) return fail(403, 'token', 'A valid console write token is required.');
        if (!JSON_TYPE.test(request.headers['content-type'] ?? '')) return fail(415, 'content-type', 'The request body must be application/json.');
        return { session };
    }

    async function consoleRoute(request, response, route) {
        if (route === 'console/shutdown') {
            // Only this machine stops the console: a proxied identity never gets more rights than the local one.
            if (request.identity?.kind !== 'local' || !sameSecret(token, request.headers['x-console-token'])) return send(response, 403, { error: { kind: 'forbidden', message: 'A valid console token is required.' } });
            send(response, 202, { stopping: true });
            return onShutdown();
        }
        if (route === 'console/pairing') {
            // `factory console pair [--phone]` in the owner's terminal: the
            // shutdown token, a direct local request, and never a browser. A
            // phone request can neither ask for a code nor name its target.
            if (!sameSecret(token, request.headers['x-console-token'])) return send(response, 403, { error: { kind: 'forbidden', message: 'A valid console token is required.' } });
            if (request.identity?.kind !== 'local' || !writeIdentity(request.identity) || request.headers.origin !== undefined || request.headers['sec-fetch-site'] !== undefined) {
                return send(response, 403, { error: { kind: 'identity', message: 'A pairing code is issued only to factory console pair.' } });
            }
            // An optional body { "target": "local" | "phone" }; none means local.
            let target = 'local';
            if (Number(request.headers['content-length'] ?? 0) > 0 || request.headers['transfer-encoding'] !== undefined) {
                if (!JSON_TYPE.test(request.headers['content-type'] ?? '')) return send(response, 415, { error: { kind: 'content-type', message: 'The request body must be application/json.' } });
                const body = await readJsonBody(request, PAIRING_BODY_LIMIT);
                if (body.refusal) return send(response, body.refusal.status, body.refusal.body, { Connection: 'close' });
                const value = body.value;
                const valid = value !== null && typeof value === 'object' && !Array.isArray(value) &&
                    Object.keys(value).every((key) => key === 'target') && ['local', 'phone'].includes(value.target ?? 'local');
                if (!valid) return send(response, 400, { error: { kind: 'body', message: 'The body is { "target": "local" } or { "target": "phone" }.' } });
                target = value.target ?? 'local';
            }
            if (target === 'phone' && !phone?.host) {
                return send(response, 409, { error: { kind: 'phone-off', message: "Phone access is not on: run 'factory console tailscale set', then restart the console." } });
            }
            const issued = pairing.issue({ target, ttl: target === 'phone' ? phonePairingTtlMs : pairingTtlMs });
            // The phone opens the ts.net page; tailscale serve adds the path secret, so the link holds none.
            const page = target === 'phone' ? `https://${phone.host}/` : `http://${CONSOLE_HOST}:${port}/`;
            return send(response, 200, { ...issued, url: `${page}#/pair?code=${issued.code}` });
        }
        if (route === 'console/pair') {
            const gate = writeGate(request, { paired: false });
            if (gate.status) return send(response, gate.status, gate.body);
            if (!JSON_TYPE.test(request.headers['content-type'] ?? '')) return send(response, 415, { error: { kind: 'content-type', message: 'The request body must be application/json.' } });
            const body = await readJsonBody(request, PAIRING_BODY_LIMIT);
            if (body.refusal) return send(response, body.refusal.status, body.refusal.body, { Connection: 'close' });
            const paired = pairing.exchange(body.value?.code, request.identity);
            if (!paired) {
                const again = request.identity?.kind === 'tailscale' ? "'factory console pair --phone'" : "'factory console pair'";
                return send(response, 403, { error: { kind: 'pairing', message: `The pairing link is used, expired, unknown or meant for another device. Run ${again} again.` } });
            }
            log(`a browser was paired (${pairing.sessionCount} paired)`);
            // The only answer that carries the write token; the page keeps it in its
            // own origin's storage, which a page on another port cannot read.
            return send(response, 200, { paired: true, writeToken: paired.writeToken, instanceId }, { 'Set-Cookie': paired.cookie });
        }
        if (route === 'console/session') {
            // Whether the token a page kept still pairs it, after a reload. It
            // needs the cookie and the token, and never returns the token.
            const gate = writeGate(request);
            if (gate.status) return send(response, gate.status, gate.body);
            const body = await readJsonBody(request, PAIRING_BODY_LIMIT);
            if (body.refusal) return send(response, body.refusal.status, body.refusal.body, { Connection: 'close' });
            return send(response, 200, { paired: true, instanceId });
        }
        return notFound(response);
    }

    async function api(request, response, url) {
        const parts = url.pathname.split('/').slice(2).map(decodeURIComponent);
        if (launchers && request.method === 'GET' && url.pathname === '/api/launchers') {
            try { return send(response, 200, await launchers.overview()); }
            catch { return send(response, 503, { error: { kind: 'launcher', message: 'Cannot read launch settings or sessions. Check the console log.' } }); }
        }
        if (launchers && request.method === 'POST' && parts.length === 3 && parts[0] === 'factories' && parts[2] === 'launch') {
            const gate = writeGate(request);
            if (gate.status) return send(response, gate.status, gate.body);
            const body = await readJsonBody(request, 512);
            if (body.refusal) return send(response, body.refusal.status, body.refusal.body, { Connection: 'close' });
            const result = await launchers.perform(parts[1], body.value, request.identity.kind === 'local');
            return send(response, result.status, result.body);
        }
        if (request.method === 'POST' && parts[0] === 'console' && parts.length === 2) return consoleRoute(request, response, parts.join('/'));
        const write = parts[0] === 'factories' && parts.length === 5 &&
            ((parts[2] === 'questions' && parts[4] === 'answer') || (parts[2] === 'tasks' && parts[4] === 'decision'));
        if (request.method === 'POST' && parts[0] === 'factories' && parts.length === 3 && parts[2] === 'remove-record') {
            const gate = writeGate(request);
            if (gate.status) return send(response, gate.status, gate.body);
            // Removing files is for the laptop's own browser, never the phone.
            if (request.identity?.kind !== 'local') return send(response, 403, { error: { kind: 'local-only', message: 'An old factory record is removed only from the console page on this computer.' } });
            const body = await readJsonBody(request, 4096);
            if (body.refusal) return send(response, body.refusal.status, body.refusal.body, { Connection: 'close' });
            const outcome = await act.removeRecord(parts[1], body.value);
            return send(response, outcome.status, outcome.body);
        }
        if (request.method === 'POST' && write) {
            const gate = writeGate(request);
            if (gate.status) return send(response, gate.status, gate.body);
            const body = await readJsonBody(request);
            if (body.refusal) return send(response, body.refusal.status, body.refusal.body, body.refusal.status === 413 ? { Connection: 'close' } : {});
            const outcome = parts[2] === 'questions' ? await act.answer(parts[1], parts[3], body.value) : await act.decide(parts[1], parts[3], body.value);
            return send(response, outcome.status, outcome.body);
        }
        if (request.method !== 'GET') return send(response, 405, { error: { kind: 'method', message: 'This console API path is read-only.' } }, { Allow: 'GET' });
        if (parts[0] === 'health' && parts.length === 1) return send(response, 200, { ok: true, instanceId, pid: process.pid, port, host, startedAt, version, tailscale: tailscaleState() });
        if (parts[0] === 'inbox' && parts.length === 1) return send(response, 200, await readModel.getInbox());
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
        if (section === 'questions' && parts.length === 5 && leaf === 'anchor') {
            if (!isRecordId(taskId)) return send(response, 400, { error: { kind: 'record-id', message: 'A record ID is qr- and 16 lower-case hexadecimal characters.' } });
            const anchor = await readModel.getQuestionAnchor(projectId, taskId);
            if (!anchor) return notFound(response, `Factory '${projectId}' is not in the status document.`);
            if (anchor.orphaned) return orphanedRecord(response, projectId);
            return anchor.unknownRecord ? notFound(response, `Factory '${projectId}' has no open question record ${taskId}.`) : send(response, 200, anchor);
        }
        if (section !== 'tasks' || !taskId || parts.length !== 5) return notFound(response);
        if (!isTaskId(taskId)) return send(response, 400, { error: { kind: 'task-id', message: TASK_ID_RULE } });
        if (leaf === 'events') {
            const events = await readModel.getTaskEvents(projectId, taskId);
            if (events?.orphaned) return orphanedRecord(response, projectId);
            return events ? send(response, 200, events) : notFound(response, `Factory '${projectId}' is not in the status document.`);
        }
        if (leaf === 'details') {
            const details = await readModel.getTaskDetails(projectId, taskId);
            if (!details) return notFound(response, `Factory '${projectId}' is not in the status document.`);
            if (details.orphaned) return orphanedRecord(response, projectId);
            if (details.unknownTask) return notFound(response, `Factory '${projectId}' does not know task '${taskId}': it is neither in its status document nor in its event log.`);
            return send(response, 200, details);
        }
        if (leaf === 'decision') {
            const details = await readModel.getDecisionDetails(projectId, taskId);
            if (!details) return notFound(response, `Factory '${projectId}' is not in the status document.`);
            if (details.orphaned) return orphanedRecord(response, projectId);
            return details.notWaiting ? notFound(response, `Task '${taskId}' does not wait for GO or MY CALL.`) : send(response, 200, details);
        }
        if (leaf === 'conversation') {
            // factory sessions parses both numbers as [int].
            const offset = pageNumber(url.searchParams.get('offset'), 0, 0, MAX_INT32);
            const limit = pageNumber(url.searchParams.get('limit'), 100, 1, 1000);
            if (Number.isNaN(offset) || Number.isNaN(limit)) return send(response, 400, { error: { kind: 'paging', message: 'offset must be from 0 to 2147483647 and limit from 1 to 1000.' } });
            const opening = conversationTarget(url.searchParams);
            if (typeof opening === 'string') return badRequest(response, 'target', opening);
            const conversation = await readModel.getConversation(projectId, taskId, { offset, limit, ...opening });
            if (conversation?.orphaned) return orphanedRecord(response, projectId);
            if (conversation?.unknownTask) return notFound(response, `Factory '${projectId}' does not know task '${taskId}': it is neither in its status document nor in its event log.`);
            return conversation ? send(response, 200, conversation) : notFound(response, `Factory '${projectId}' is not in the status document.`);
        }
        return notFound(response);
    }

    // GET /api/metrics and /api/factories/<id>/metrics, ?weeks=1-26 (default 8).
    async function metrics(response, url, projectId) {
        const weeks = pageNumber(url.searchParams.get('weeks'), 8, 1, 26);
        if (Number.isNaN(weeks)) return send(response, 400, { error: { kind: 'weeks', message: 'weeks must be a whole number from 1 to 26.' } });
        const result = await readModel.getMetrics({ weeks, projectId });
        if (result?.orphaned) return orphanedRecord(response, projectId, 'it has no metrics');
        return result ? send(response, 200, result) : notFound(response, `Factory '${projectId}' is not in the status document.`);
    }

    // GET /api/factories/<projectId>/search?q=<text>[&taskId=<id>][&offset][&limit]
    async function search(response, url, projectId) {
        const query = url.searchParams.get('q');
        const length = query === null ? 0 : [...query].length;
        if (length < 1 || length > QUERY_MAX || !query.trim()) return badRequest(response, 'query', `q must be 1 to ${QUERY_MAX} characters of text.`);
        const taskId = url.searchParams.get('taskId');
        if (taskId !== null && !isTaskId(taskId)) return badRequest(response, 'task-id', TASK_ID_RULE);
        const offset = pageNumber(url.searchParams.get('offset'), 0, 0, 100_000);
        const limit = pageNumber(url.searchParams.get('limit'), 20, 1, 100);
        if (Number.isNaN(offset) || Number.isNaN(limit)) return badRequest(response, 'paging', 'offset must be from 0 to 100000 and limit from 1 to 100.');
        const found = await readModel.search(projectId, { query, taskId, offset, limit });
        if (!found) return notFound(response, `Factory '${projectId}' is not in the status document.`);
        if (found.orphaned) return orphanedRecord(response, projectId);
        if (found.unknownTask) return notFound(response, `Factory '${projectId}' does not know task '${taskId}': it is neither in its status document nor in its event log.`);
        return send(response, 200, found);
    }

    function serveStatic(request, response, url) {
        if (request.method !== 'GET' && request.method !== 'HEAD') return send(response, 405, { error: { kind: 'method', message: 'Method not allowed.' } }, { Allow: 'GET' });
        if (url.pathname === '/favicon.ico' || url.pathname === '/favicon.svg') {
            response.writeHead(200, { ...SECURITY_HEADERS, 'Content-Type': 'image/svg+xml', 'Cache-Control': 'no-cache' });
            return response.end(request.method === 'HEAD' ? undefined : ICON);
        }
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
