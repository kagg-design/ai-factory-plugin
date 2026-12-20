import assert from 'node:assert/strict';
import test from 'node:test';
import { createConsoleApp } from '../server/app.js';
import { CONSOLE_HOST } from '../server/config.js';
import { directLoopbackResolver } from '../server/identity.js';
import { SseHub } from '../server/sse.js';
import { fakeSources, rawRequest, startConsole } from './helpers.js';

test('the console listens on 127.0.0.1 only', async () => {
    const consoleApp = await startConsole();
    try {
        const address = consoleApp.app.server.address();
        assert.equal(address.address, '127.0.0.1');
        assert.equal(address.family, 'IPv4');
        const health = await rawRequest(consoleApp.port);
        assert.equal(health.status, 200);
        assert.equal(JSON.parse(health.text).host, CONSOLE_HOST);
    } finally {
        await consoleApp.close();
    }
});

test('any other bind address is refused before listening', () => {
    for (const host of ['0.0.0.0', '::', 'localhost', '192.168.1.10', '']) {
        assert.throws(() => createConsoleApp({ host, port: 50000, hub: new SseHub({ instanceId: 'x' }) }), /binds 127\.0\.0\.1 only/);
    }
});

test('a foreign Host header is refused (DNS rebinding)', async () => {
    const consoleApp = await startConsole();
    try {
        for (const host of ['evil.example.com', `evil.example.com:${consoleApp.port}`, '127.0.0.1:1', `0.0.0.0:${consoleApp.port}`]) {
            const response = await rawRequest(consoleApp.port, { headers: { host } });
            assert.equal(response.status, 403, host);
            assert.match(response.text, /host/);
        }
        assert.equal((await rawRequest(consoleApp.port, { headers: { host: `localhost:${consoleApp.port}` } })).status, 200);
    } finally {
        await consoleApp.close();
    }
});

test('a request a page on another site makes the browser send is refused', async () => {
    const sources = fakeSources();
    const consoleApp = await startConsole({ sources });
    const own = `http://127.0.0.1:${consoleApp.port}`;
    const conversation = '/api/factories/example-0a1b2c3d/tasks/T-42/conversation';
    const foreign = 'http://example.invalid';
    try {
        const refused = [
            [{ 'Sec-Fetch-Site': 'cross-site' }, 'cross-site'],
            [{ 'Sec-Fetch-Site': 'same-site' }, 'cross-site'],
            [{ 'Sec-Fetch-Site': 'cross-site', Origin: foreign }, 'cross-site'],
            [{ Origin: foreign }, 'origin'],
            [{ Origin: 'null' }, 'origin'],
            [{ Origin: `http://127.0.0.1:${consoleApp.port + 1}` }, 'origin'],
            [{ Origin: `https://127.0.0.1:${consoleApp.port}` }, 'origin'],
            [{ Origin: `${own}/` }, 'origin'],
        ];
        for (const [headers, reason] of refused) {
            for (const target of [conversation, '/api/stream', '/api/health', '/']) {
                const response = await rawRequest(consoleApp.port, { path: target, headers });
                assert.equal(response.status, 403, `${JSON.stringify(headers)} ${target}`);
                assert.match(response.text, new RegExp(`\\(${reason}\\)`));
            }
        }
        const shutdown = await rawRequest(consoleApp.port, { path: '/api/console/shutdown', method: 'POST', headers: { Origin: foreign, 'X-Console-Token': 'test-token' } });
        assert.equal(shutdown.status, 403);
        assert.equal(consoleApp.shutdowns, 0);
        assert.deepEqual(sources.calls.filter(([name]) => name === 'reconcile' || name === 'sessions'), [], 'no child process for a refused request');

        for (const headers of [{ 'Sec-Fetch-Site': 'same-origin' }, { 'Sec-Fetch-Site': 'none' }, { Origin: own, 'Sec-Fetch-Site': 'same-origin' }, { Origin: `http://localhost:${consoleApp.port}` }]) {
            assert.equal((await rawRequest(consoleApp.port, { headers })).status, 200, JSON.stringify(headers));
        }
    } finally {
        await consoleApp.close();
    }
});

test('without phone access configured, proxied requests are refused', async () => {
    const consoleApp = await startConsole();
    try {
        for (const header of ['Tailscale-User-Login', 'X-Forwarded-For', 'Forwarded']) {
            const response = await rawRequest(consoleApp.port, { headers: { [header]: 'owner@example.test' } });
            assert.equal(response.status, 403, header);
            assert.match(response.text, /proxied/);
        }
    } finally {
        await consoleApp.close();
    }
});

test('the identity hook accepts a resolver placed before the loopback resolver', async () => {
    const owner = (request) => (request.headers['tailscale-user-login'] === 'owner@example.test'
        ? { identity: { kind: 'tailscale', login: 'owner@example.test' } } : null);
    const consoleApp = await startConsole({ identityResolvers: [owner, directLoopbackResolver] });
    try {
        assert.equal((await rawRequest(consoleApp.port, { headers: { 'Tailscale-User-Login': 'owner@example.test' } })).status, 200);
        assert.equal((await rawRequest(consoleApp.port, { headers: { 'Tailscale-User-Login': 'someone@example.test' } })).status, 403);
        assert.equal((await rawRequest(consoleApp.port)).status, 200);
    } finally {
        await consoleApp.close();
    }
});

test('a resolver may decide asynchronously and route a rewritten path', async () => {
    const proxied = async (request) => (request.url.startsWith('/p/') ? { identity: { kind: 'tailscale', login: 'a@b' }, url: request.url.slice(2) } : null);
    const consoleApp = await startConsole({ identityResolvers: [proxied, async () => null, directLoopbackResolver] });
    try {
        assert.equal(JSON.parse((await rawRequest(consoleApp.port, { path: '/p/api/health' })).text).ok, true, 'routed as /api/health');
        assert.equal((await rawRequest(consoleApp.port)).status, 200, 'an asynchronous null falls through');
        const refused = await startConsole({ identityResolvers: [async () => ({ reject: 'later' }), directLoopbackResolver] });
        try { assert.match((await rawRequest(refused.port)).text, /\(later\)/); } finally { await refused.close(); }
        const failing = await startConsole({ identityResolvers: [async () => { throw new Error('boom'); }] });
        try { assert.match((await rawRequest(failing.port)).text, /\(identity-error\)/); } finally { await failing.close(); }
        const proxiedStop = await rawRequest(consoleApp.port, { path: '/p/api/console/shutdown', method: 'POST', headers: { 'X-Console-Token': 'test-token' } });
        assert.equal(proxiedStop.status, 403, 'only the local identity may stop the console');
        assert.equal(consoleApp.shutdowns, 0);
    } finally {
        await consoleApp.close();
    }
});
