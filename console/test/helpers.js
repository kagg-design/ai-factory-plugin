// Shared test helpers: fixture sources and a console app on a free loopback port.

import http from 'node:http';
import net from 'node:net';
import { createConsoleApp } from '../server/app.js';
import { ReadModel } from '../server/read-model.js';
import { SseHub } from '../server/sse.js';
import { fixture } from './fixtures.js';

export { event, fixture, pagedConversation } from './fixtures.js';

// Sources over fixture data. Every call is recorded so a test can check what was read.
// questions: repository path -> `factory question list --json --all` output, or an Error.
export function fakeSources({ status = fixture('status-v1.json'), events = {}, conversation = fixture('sessions-problems.json'), probe, metrics = null,
    questions = { 'C:\\src\\example': fixture('questions-v1.json') }, inspect = '', answer, decide, removeRecord } = {}) {
    const calls = [];
    const state = { status, events, conversation, probe: probe ?? { projects: {}, homes: {} }, metrics, questions, inspect };
    return {
        calls, state,
        async readStatus() { calls.push(['status']); if (state.status instanceof Error) throw state.status; return structuredClone(state.status); },
        async readEvents({ projectData, taskId = '' }) {
            calls.push(['events', projectData, taskId]);
            const read = state.events[projectData] ?? { events: [], complete: true, passes: 1 };
            if (read instanceof Error) throw read;
            const list = taskId ? read.events.filter((item) => item.taskId === taskId) : read.events;
            const replayedStatuses = {};
            for (const item of list) if (item.type.startsWith('task.') && item.toStatus) replayedStatuses[item.taskId] = item.toStatus;
            return { events: structuredClone(list), complete: read.complete, passes: read.passes, replayedStatuses };
        },
        async reconcile({ repositoryPath }) { calls.push(['reconcile', repositoryPath]); },
        async readConversation(args) {
            calls.push(['sessions', args]);
            const read = typeof state.conversation === 'function' ? await state.conversation(args) : state.conversation;
            if (read instanceof Error) throw read;
            return structuredClone(read);
        },
        async probe(args) { calls.push(['probe', args]); return structuredClone(state.probe); },
        // The report itself is computed in PowerShell (tests/factory-event-metrics.tests.ps1).
        async readMetrics(args) {
            calls.push(['metrics', structuredClone(args)]);
            if (state.metrics instanceof Error) throw state.metrics;
            return structuredClone(state.metrics ?? { schemaVersion: 1, weeks: args.weeks, factories: args.projects.map((project) => ({ projectId: project.projectId, error: project.error ?? null })) });
        },
        async readQuestions({ repositoryPath, all = false }) {
            calls.push(['questions', repositoryPath, all]);
            const list = state.questions[repositoryPath];
            if (list instanceof Error) throw list;
            if (!list) throw new Error(`no questions fixture for ${repositoryPath}`);
            const copy = structuredClone(list);
            if (!all) copy.records = copy.records.filter((record) => record.status === 'open');
            return copy;
        },
        async readTaskDetails(args) { calls.push(['inspect', args]); if (state.inspect instanceof Error) throw state.inspect; return state.inspect; },
        async answerQuestion(args) { calls.push(['answer', args]); return answer ? answer(args, state) : { recordId: args.recordId, status: 'answered' }; },
        async decideTask(args) { calls.push(['decide', args]); return decide ? decide(args, state) : { output: `${args.decision} done` }; },
        async removeRecord(args) { calls.push(['remove-record', args]); return removeRecord ? removeRecord(args, state) : { schemaVersion: 1, projectId: args.projectId, removed: true }; },
        close() {},
    };
}

export function freePort() {
    return new Promise((resolve, reject) => {
        const probe = net.createServer();
        probe.once('error', reject);
        probe.listen({ host: '127.0.0.1', port: 0 }, () => {
            const { port } = probe.address();
            probe.close(() => resolve(port));
        });
    });
}

export async function startConsole({ sources = fakeSources(), staticDir = null, token = 'test-token', identityResolvers, onConnection, tailscaleState, readModelOptions = {}, appOptions = {} } = {}) {
    const port = await freePort();
    const readModel = new ReadModel({ sources, probeIntervalMs: 50, statusChangeMinMs: 0, questionMinIntervalMs: 0, ...readModelOptions });
    const hub = new SseHub({ instanceId: 'run1', heartbeatMs: 60_000, onClientsChanged: (count) => readModel.setActive(count > 0) });
    readModel.on('status', (snapshot) => hub.publish('status', snapshot));
    readModel.on('events', (change) => hub.publish('events', change));
    readModel.on('questions', (change) => hub.publish('questions', change));
    let shutdowns = 0;
    const app = createConsoleApp({ port, readModel, hub, staticDir, token, instanceId: 'run1', identityResolvers, onConnection, tailscaleState, onShutdown: () => { shutdowns++; }, ...appOptions });
    await app.listen();
    return {
        port, app, readModel, hub, sources,
        url: (pathname) => `http://127.0.0.1:${port}${pathname}`,
        get shutdowns() { return shutdowns; },
        async close() { await readModel.close(); await app.close(); },
    };
}

export async function getJson(url, init) {
    const response = await fetch(url, init);
    return { status: response.status, body: await response.json() };
}

// Raw request with chosen headers, for Host and proxy header checks. body is
// sent with Content-Length, or in 1 KiB chunks without one when chunked is set.
export function rawRequest(port, { path: target = '/api/health', method = 'GET', headers = {}, body = null, chunked = false } = {}) {
    const all = body !== null && !chunked ? { 'Content-Length': Buffer.byteLength(body), ...headers } : headers;
    return new Promise((resolve, reject) => {
        let answered = false;
        const request = http.request({ host: '127.0.0.1', port, path: target, method, headers: all, setHost: !('host' in headers) }, (response) => {
            const chunks = [];
            response.on('data', (chunk) => chunks.push(chunk));
            response.on('end', () => {
                answered = true;
                const text = Buffer.concat(chunks).toString('utf8');
                let json = null;
                try { json = JSON.parse(text); } catch { /* not JSON */ }
                resolve({ status: response.statusCode, headers: response.headers, text, body: json });
            });
        });
        // A refused oversize body may close the connection while it is still being sent.
        request.on('error', (error) => { if (!answered) reject(error); });
        if (body !== null && chunked) {
            const bytes = Buffer.from(body);
            for (let offset = 0; offset < bytes.length; offset += 1024) request.write(bytes.subarray(offset, offset + 1024));
        } else if (body !== null) request.write(body);
        request.end();
    });
}

// The headers a browser sends from the console's own page.
export const pageHeaders = (port) => ({ Origin: `http://127.0.0.1:${port}`, 'Sec-Fetch-Site': 'same-origin' });

// What `factory console pair` and the pairing page do: ask for a code with the
// shutdown token, then exchange it from the page. Returns the paired cookie,
// the write token and the headers a paired page sends with a write.
export async function pairBrowser(port, shutdownToken = 'test-token') {
    const issued = await rawRequest(port, { path: '/api/console/pairing', method: 'POST', headers: { 'X-Console-Token': shutdownToken } });
    if (issued.status !== 200) throw new Error(`pairing code refused: ${issued.text}`);
    const exchanged = await rawRequest(port, { path: '/api/console/pair', method: 'POST', headers: { ...pageHeaders(port), 'Content-Type': 'application/json' }, body: JSON.stringify({ code: issued.body.code }) });
    if (exchanged.status !== 200) throw new Error(`pairing refused: ${exchanged.text}`);
    const cookie = exchanged.headers['set-cookie'][0].split(';')[0];
    const token = exchanged.body.writeToken;
    return { cookie, token, setCookie: exchanged.headers['set-cookie'][0], issued: issued.body, headers: { ...pageHeaders(port), Cookie: cookie, 'X-Console-Write-Token': token } };
}
