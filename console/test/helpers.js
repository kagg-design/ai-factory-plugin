// Shared test helpers: fixture sources and a console app on a free loopback port.

import http from 'node:http';
import net from 'node:net';
import { createConsoleApp } from '../server/app.js';
import { ReadModel } from '../server/read-model.js';
import { SseHub } from '../server/sse.js';
import { fixture } from './fixtures.js';

export { event, fixture, pagedConversation } from './fixtures.js';

// Sources over fixture data. Every call is recorded so a test can check what was read.
export function fakeSources({ status = fixture('status-v1.json'), events = {}, conversation = fixture('sessions-problems.json'), probe, metrics = null } = {}) {
    const calls = [];
    const state = { status, events, conversation, probe: probe ?? { projects: {}, homes: {} }, metrics };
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

export async function startConsole({ sources = fakeSources(), staticDir = null, token = 'test-token', identityResolvers, onConnection, tailscaleState, readModelOptions = {} } = {}) {
    const port = await freePort();
    const readModel = new ReadModel({ sources, probeIntervalMs: 50, statusChangeMinMs: 0, ...readModelOptions });
    const hub = new SseHub({ instanceId: 'run1', heartbeatMs: 60_000, onClientsChanged: (count) => readModel.setActive(count > 0) });
    readModel.on('status', (snapshot) => hub.publish('status', snapshot));
    readModel.on('events', (change) => hub.publish('events', change));
    let shutdowns = 0;
    const app = createConsoleApp({ port, readModel, hub, staticDir, token, instanceId: 'run1', identityResolvers, onConnection, tailscaleState, onShutdown: () => { shutdowns++; } });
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

// Raw request with chosen headers, for Host and proxy header checks.
export function rawRequest(port, { path: target = '/api/health', method = 'GET', headers = {} } = {}) {
    return new Promise((resolve, reject) => {
        const request = http.request({ host: '127.0.0.1', port, path: target, method, headers, setHost: !('host' in headers) }, (response) => {
            const chunks = [];
            response.on('data', (chunk) => chunks.push(chunk));
            response.on('end', () => resolve({ status: response.statusCode, headers: response.headers, text: Buffer.concat(chunks).toString('utf8') }));
        });
        request.on('error', reject);
        request.end();
    });
}
