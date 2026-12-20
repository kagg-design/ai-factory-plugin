import assert from 'node:assert/strict';
import http from 'node:http';
import test from 'node:test';
import { directLoopbackResolver } from '../server/identity.js';
import { createPhoneAccess, stripSecretPath } from '../server/tailscale.js';
import { startConsole } from './helpers.js';

const HOST = 'laptop.tail1234.ts.net';
const OWNER = 'owner@example.test';
const SECRET = 'a'.repeat(64);
const SERVICE_PID = 4321;
const SERVICE = `SERVICE_NAME: Tailscale\r\n        STATE              : 4  RUNNING\r\n        PID                : ${SERVICE_PID}\r\n`;
const SELF = { BackendState: 'Running', Self: { DNSName: `${HOST}.`, TailscaleIPs: ['100.101.102.103', 'fd7a:115c:a1e0::1'] } };

// A console with phone access, where `outputs` stands in for tailscale, sc and netstat.
async function startPhoneConsole() {
    const ports = [];
    const outputs = { serve: {}, status: SELF, service: SERVICE, owner: SERVICE_PID, netstat: 0, child: 0 };
    let access = null;
    // The port is known only once the console listens, so phone access is bound late.
    const consoleApp = await startConsole({
        identityResolvers: [(request, context) => access.resolver(request, context), directLoopbackResolver],
        onConnection: (socket) => { ports.push(socket.remotePort); access.onConnection(socket); },
        tailscaleState: () => access.state(),
    });
    const { port } = consoleApp;
    const run = async (file, args) => {
        outputs.child++;
        if (file === 'netstat') {
            outputs.netstat++;
            return ports.map((client) => `  TCP    127.0.0.1:${client}    127.0.0.1:${port}    ESTABLISHED     ${outputs.owner}`).join('\r\n');
        }
        if (file === 'sc') return outputs.service;
        return JSON.stringify(args[0] === 'serve' ? outputs.serve : outputs.status);
    };
    access = createPhoneAccess({ config: { ownerLogin: OWNER, host: HOST, pathSecret: SECRET }, port, run, tailscale: 'tailscale', platform: 'win32' });
    outputs.serve = { TCP: { 443: { HTTPS: true } }, Web: { [`${HOST}:443`]: { Handlers: { '/': { Proxy: `http://127.0.0.1:${port}/${SECRET}` } } } } };
    await access.refresh();
    return { consoleApp, outputs, access, port };
}

const OK_HEADERS = { host: HOST, 'tailscale-user-login': OWNER, 'tailscale-user-name': 'Owner', 'x-forwarded-for': '100.64.0.7', 'x-forwarded-host': HOST, 'x-forwarded-proto': 'https' };

// One new connection per request, as a new tailscaled connection would be.
function send(port, { path = `/${SECRET}/api/health`, headers = OK_HEADERS, method = 'GET' } = {}) {
    return new Promise((resolve, reject) => {
        const request = http.request({ host: '127.0.0.1', port, path, method, headers, setHost: !('host' in headers), agent: false }, (response) => {
            const chunks = [];
            response.on('data', (chunk) => chunks.push(chunk));
            response.on('end', () => resolve({ status: response.statusCode, text: Buffer.concat(chunks).toString('utf8') }));
        });
        request.on('error', reject);
        request.end();
    });
}

test('the secret prefix is matched exactly and removed before routing', () => {
    assert.equal(stripSecretPath(`/${SECRET}/api/health?x=1`, SECRET), '/api/health?x=1');
    assert.equal(stripSecretPath(`/${SECRET}`, SECRET), '/');
    assert.equal(stripSecretPath(`/${SECRET}?x`, SECRET), '/?x');
    assert.equal(stripSecretPath(`/${SECRET}b/api`, SECRET), null);
    assert.equal(stripSecretPath(`/${SECRET.slice(1)}/api`, SECRET), null);
    assert.equal(stripSecretPath('/api/health', SECRET), null);
    assert.equal(stripSecretPath('/x', ''), null);
});

const refusal = (response) => /\(([^)]+)\)/.exec(JSON.parse(response.text).error?.message ?? '')?.[1];

test('the owner through tailscale serve, with proof, is accepted', async () => {
    const { consoleApp, outputs, port } = await startPhoneConsole();
    try {
        const health = await send(port);
        assert.equal(health.status, 200, health.text);
        const body = JSON.parse(health.text);
        assert.deepEqual([body.tailscale.configured, body.tailscale.ownerLogin, body.tailscale.blocked, body.tailscale.funnel], [true, OWNER, null, false]);
        assert.doesNotMatch(health.text, new RegExp(SECRET), 'the secret never leaves the console');
        assert.equal((await send(port, { path: `/${SECRET}/api/factories`, headers: { ...OK_HEADERS, origin: `https://${HOST}`, 'sec-fetch-site': 'same-origin' } })).status, 200);
        assert.equal(outputs.netstat, 2, 'one lookup per new connection');
    } finally {
        await consoleApp.close();
    }
});

test('a missing or foreign Tailscale login is refused before any lookup', async () => {
    const { consoleApp, outputs, port } = await startPhoneConsole();
    try {
        const { 'tailscale-user-login': _login, ...withoutLogin } = OK_HEADERS;
        assert.equal(refusal(await send(port, { headers: withoutLogin })), 'tailscale-login-missing');
        assert.equal(refusal(await send(port, { headers: { ...OK_HEADERS, 'tailscale-user-login': '  ' } })), 'tailscale-login-missing');
        for (const login of ['someone@example.test', 'Owner@example.test', 'owner@example.test.evil', 'owner@EXAMPLE.test']) {
            assert.equal(refusal(await send(port, { headers: { ...OK_HEADERS, 'tailscale-user-login': login } })), 'tailscale-login', login);
        }
        assert.equal((await send(port, { headers: { ...OK_HEADERS, 'tailscale-user-login': ` ${OWNER} ` } })).status, 200, 'trimmed');
        assert.equal(outputs.netstat, 1, 'refused requests start no child process');
    } finally {
        await consoleApp.close();
    }
});

test('a forged identity from a local process is refused', async () => {
    const { consoleApp, outputs, access, port } = await startPhoneConsole();
    try {
        // The right headers without the secret: the proof of origin is missing.
        for (const path of ['/api/health', `/${SECRET.slice(2)}/api/health`, `/${SECRET}x/api/health`]) {
            assert.equal(refusal(await send(port, { path })), 'proxy-proof', path);
        }
        assert.equal(outputs.netstat, 0);
        // The secret too (read from tailscaled), but the connection is not tailscaled's.
        outputs.owner = process.pid;
        assert.equal(refusal(await send(port)), 'proxy-process');
        // The service is gone: its PID can no longer prove anything.
        outputs.owner = SERVICE_PID;
        outputs.service = SERVICE.replace('4  RUNNING', '1  STOPPED');
        await access.refresh();
        assert.equal(refusal(await send(port)), 'serve-state-unknown');
    } finally {
        await consoleApp.close();
    }
});

test('the factory and metrics endpoints route on the stripped path behind the same checks', async () => {
    const { consoleApp, outputs, port } = await startPhoneConsole();
    try {
        for (const target of ['/api/metrics?weeks=4', '/api/factories/example-0a1b2c3d', '/api/factories/example-0a1b2c3d/metrics']) {
            const answer = await send(port, { path: `/${SECRET}${target}` });
            assert.equal(answer.status, 200, `${target}: ${answer.text}`);
            assert.equal(refusal(await send(port, { path: target })), 'proxy-proof', target);
            assert.equal(refusal(await send(port, { path: `/${SECRET}${target}`, headers: { ...OK_HEADERS, 'tailscale-user-login': 'someone@example.test' } })), 'tailscale-login', target);
        }
        assert.equal(JSON.parse((await send(port, { path: `/${SECRET}/api/metrics?weeks=4` })).text).scope, 'all');
        assert.equal(JSON.parse((await send(port, { path: `/${SECRET}/api/factories/example-0a1b2c3d/metrics` })).text).scope, 'factory');
        assert.equal(outputs.netstat, 5, 'only the requests with the secret are looked up');
    } finally {
        await consoleApp.close();
    }
});

test('a refusal closes the kept-alive connection, and the next connection is proven again', async () => {
    const { consoleApp, outputs, port } = await startPhoneConsole();
    const agent = new http.Agent({ keepAlive: true, maxSockets: 1 });
    const viaPool = () => new Promise((resolve, reject) => {
        const request = http.request({ host: '127.0.0.1', port, path: `/${SECRET}/api/health`, headers: OK_HEADERS, setHost: false, agent }, (response) => {
            response.resume();
            response.on('end', () => resolve({ status: response.statusCode, connection: response.headers.connection, socket: request.socket }));
        });
        request.on('error', reject);
        request.end();
    });
    try {
        // tailscaled restarted: its pooled connection is not owned by the service PID that was read.
        outputs.owner = process.pid;
        const refused = await viaPool();
        assert.deepEqual([refused.status, refused.connection], [403, 'close']);
        outputs.owner = SERVICE_PID;
        const accepted = await viaPool();
        assert.equal(accepted.status, 200);
        assert.notEqual(accepted.socket, refused.socket, 'the refused connection was not reused');
        assert.equal(outputs.netstat, 2);
        assert.equal((await viaPool()).socket, accepted.socket, 'an accepted connection is kept alive');
        assert.equal(outputs.netstat, 2, 'and its proof is reused');
    } finally {
        agent.destroy();
        await consoleApp.close();
    }
});

test('a wrong Host and a cross-site request are refused', async () => {
    const { consoleApp, port } = await startPhoneConsole();
    try {
        const refused = [
            [{ host: 'other.tail1234.ts.net' }, 'host'],
            [{ host: `127.0.0.1:${port}` }, 'host'],
            [{ host: `${HOST}.evil.example` }, 'host'],
            [{ 'x-forwarded-host': 'evil.example' }, 'host'],
            [{ origin: 'https://example.invalid' }, 'origin'],
            [{ origin: `http://${HOST}` }, 'origin'],
            [{ origin: `http://127.0.0.1:${port}` }, 'origin'],
            [{ 'sec-fetch-site': 'cross-site' }, 'cross-site'],
            [{ 'sec-fetch-site': 'same-site', origin: `https://${HOST}` }, 'cross-site'],
        ];
        for (const [headers, reason] of refused) {
            assert.equal(refusal(await send(port, { headers: { ...OK_HEADERS, ...headers } })), reason, JSON.stringify(headers));
        }
        assert.equal((await send(port, { headers: { ...OK_HEADERS, host: `${HOST.toUpperCase()}:443` } })).status, 200);
    } finally {
        await consoleApp.close();
    }
});

test('Funnel, in a request or in the serve configuration, refuses proxied access', async () => {
    const { consoleApp, outputs, access, port } = await startPhoneConsole();
    try {
        assert.equal(refusal(await send(port, { headers: { ...OK_HEADERS, 'tailscale-funnel-request': '?1' } })), 'funnel');
        outputs.serve = { ...outputs.serve, AllowFunnel: { [`${HOST}:443`]: true } };
        await access.refresh();
        assert.equal(refusal(await send(port)), 'funnel');
        const health = JSON.parse((await send(port, { path: '/api/health', headers: {} })).text);
        assert.deepEqual([health.tailscale.funnel, health.tailscale.blocked], [true, 'funnel'], 'status reports it');
        outputs.serve = '{ broken';
        await access.refresh();
        assert.equal(refusal(await send(port)), 'serve-state-unknown', 'unknown is refused');
    } finally {
        await consoleApp.close();
    }
});

test('a request from this machine through its own ts.net name is refused', async () => {
    const { consoleApp, port } = await startPhoneConsole();
    try {
        for (const source of ['100.101.102.103', 'fd7a:115c:a1e0::1', '127.0.0.1', '::1', '::ffff:127.0.0.1']) {
            assert.equal(refusal(await send(port, { headers: { ...OK_HEADERS, 'x-forwarded-for': source } })), 'self-origin', source);
        }
        for (const source of [undefined, '', 'unknown', '100.64.0.7, 100.64.0.8']) {
            const headers = { ...OK_HEADERS, 'x-forwarded-for': source };
            if (source === undefined) delete headers['x-forwarded-for'];
            assert.equal(refusal(await send(port, { headers })), 'forwarded-for', String(source));
        }
    } finally {
        await consoleApp.close();
    }
});

test('direct loopback requests behave as before, and only they may stop the console', async () => {
    const { consoleApp, outputs, port } = await startPhoneConsole();
    try {
        assert.equal((await send(port, { path: '/api/health', headers: {} })).status, 200);
        assert.equal(refusal(await send(port, { path: '/api/health', headers: { 'x-forwarded-for': '100.64.0.7' } })), 'proxied');
        assert.equal(refusal(await send(port, { path: '/api/health', headers: { host: HOST } })), 'host');
        assert.equal(refusal(await send(port, { path: '/api/health', headers: { origin: 'https://example.invalid' } })), 'origin');
        const proxiedStop = await send(port, { path: `/${SECRET}/api/console/shutdown`, method: 'POST', headers: { ...OK_HEADERS, 'x-console-token': 'test-token' } });
        assert.equal(proxiedStop.status, 403);
        assert.equal(consoleApp.shutdowns, 0, 'the tailscale identity has no more rights than the local one');
        assert.equal((await send(port, { path: '/api/console/shutdown', method: 'POST', headers: { 'x-console-token': 'test-token' } })).status, 202);
        assert.equal(consoleApp.shutdowns, 1);
        assert.equal(outputs.netstat, 1, 'only the proxied request looked up its connection');
    } finally {
        await consoleApp.close();
    }
});
