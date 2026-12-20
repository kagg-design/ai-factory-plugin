import assert from 'node:assert/strict';
import test from 'node:test';
import { pageHeaders, pairBrowser, rawRequest, startConsole } from './helpers.js';

const json = { 'Content-Type': 'application/json' };
const ANSWER_PATH = '/api/factories/example-0a1b2c3d/questions/qr-1f0c9a2b3c4d5e6f/answer';
const ANSWER = JSON.stringify({ answers: [{ number: 1, choice: 'yes' }, { number: 2, choice: 'no' }], expectedVersion: '2026-12-19T10:05:00.0000000Z' });

async function withConsole(options, body) {
    const consoleApp = await startConsole(options);
    try { await body(consoleApp); } finally { await consoleApp.close(); }
}

const DECISION_PATH = '/api/factories/example-0a1b2c3d/tasks/T-42/decision';
const GO = JSON.stringify({ decision: 'go', expectedVersion: 'awaiting-approval@2026-12-17T15:00:00Z' });
const HOUR = 3_600_000;

const issue = (port, headers = { 'X-Console-Token': 'test-token' }) => rawRequest(port, { path: '/api/console/pairing', method: 'POST', headers });
const exchange = (port, code, headers = pageHeaders(port)) => rawRequest(port, { path: '/api/console/pair', method: 'POST', headers: { ...headers, ...json }, body: JSON.stringify({ code }) });
const session = (port, headers) => rawRequest(port, { path: '/api/console/session', method: 'POST', headers: { ...headers, ...json }, body: '{}' });
const post = (port, target, headers, body) => rawRequest(port, { path: target, method: 'POST', headers: { ...headers, ...json }, body });
const writes = (sources) => sources.calls.filter(([name]) => name === 'answer' || name === 'decide');

test('an unpaired local client cannot obtain a write token or write', () => withConsole({}, async ({ port, sources }) => {
    // The open GET that served the token is gone.
    const open = await rawRequest(port, { path: '/api/console/session' });
    assert.equal(open.status, 404);
    assert.doesNotMatch(open.text, /writeToken/);
    // No Origin and no cookie is what curl or a worker shell sends.
    for (const headers of [{}, pageHeaders(port), { Cookie: `factory_console_${port}=${'0'.repeat(64)}` }]) {
        const read = await session(port, headers);
        assert.ok([401, 403].includes(read.status), `${JSON.stringify(headers)}: ${read.text}`);
        assert.equal(read.body.writeToken, undefined);
    }
    const write = await rawRequest(port, { path: ANSWER_PATH, method: 'POST', headers: { ...json, 'X-Console-Write-Token': '0'.repeat(64) }, body: ANSWER });
    assert.equal(write.status, 403);
    assert.equal(write.body.error.kind, 'browser-required');
    // A pairing code needs the shutdown token and is never issued to a browser page.
    assert.equal((await issue(port, {})).status, 403);
    assert.equal((await issue(port, { 'X-Console-Token': 'wrong' })).status, 403);
    assert.equal((await issue(port, { 'X-Console-Token': 'test-token', ...pageHeaders(port) })).status, 403);
    assert.deepEqual(writes(sources), []);
}));

test('a pairing code is exchanged once, from the console page, for a strict HttpOnly cookie', () => withConsole({}, async ({ port }) => {
    const issued = (await issue(port)).body;
    assert.equal(issued.url, `http://127.0.0.1:${port}/#/pair?code=${issued.code}`);
    const fromScript = await exchange(port, issued.code, {});
    assert.equal(fromScript.status, 403, 'a script without the page Origin cannot exchange it');
    assert.equal(fromScript.body.error.kind, 'browser-required');
    const paired = await exchange(port, issued.code);
    assert.equal(paired.status, 200, paired.text);
    const cookie = paired.headers['set-cookie'][0];
    assert.match(cookie, new RegExp(`^factory_console_${port}=[0-9a-f]{64}; HttpOnly; SameSite=Strict; Path=/$`));
    const used = await exchange(port, issued.code);
    assert.equal(used.status, 403);
    assert.equal(used.body.error.kind, 'pairing');
    assert.equal(used.headers['set-cookie'], undefined);
    assert.equal(paired.body.instanceId, 'run1', 'the page keeps the token with the console start it belongs to');
}));

test('the paired cookie alone, as a page on another 127.0.0.1 port receives it, yields no token and no write', () => withConsole({}, async ({ port, sources }) => {
    const { cookie, token, headers } = await pairBrowser(port);
    // A preview server forging the console page's browser headers around the cookie.
    const forged = { ...pageHeaders(port), Cookie: cookie };
    for (const extra of [{}, { 'X-Console-Write-Token': '' }, { 'X-Console-Write-Token': '0'.repeat(64) }]) {
        const read = await session(port, { ...forged, ...extra });
        assert.equal(read.status, 403, read.text);
        assert.equal(read.body.error.kind, 'token');
        assert.doesNotMatch(read.text, new RegExp(token));
        for (const target of [ANSWER_PATH, DECISION_PATH]) {
            const write = await post(port, target, { ...forged, ...extra }, target === ANSWER_PATH ? ANSWER : GO);
            assert.equal(write.status, 403, `${target}: ${write.text}`);
            assert.equal(write.body.error.kind, 'token');
        }
    }
    assert.deepEqual(writes(sources), []);
    // The paired page, after a reload, checks the token it kept: nothing new comes back.
    const reload = await session(port, headers);
    assert.equal(reload.status, 200, reload.text);
    assert.deepEqual(reload.body, { paired: true, instanceId: 'run1' });
    assert.equal((await post(port, ANSWER_PATH, headers, ANSWER)).status, 200, 'the paired page still answers');
    assert.equal((await post(port, DECISION_PATH, headers, GO)).status, 200, 'the paired page still GOes');
    assert.equal(writes(sources).length, 2);
    // Without the console Origin the cookie and token are still refused.
    assert.equal((await post(port, ANSWER_PATH, { Cookie: cookie, 'X-Console-Write-Token': token }, ANSWER)).body.error.kind, 'browser-required');
    assert.equal((await post(port, ANSWER_PATH, { ...headers, Origin: 'http://127.0.0.1:5173', 'Sec-Fetch-Site': 'same-site' }, ANSWER)).status, 403, 'a page on another port');
    assert.equal(writes(sources).length, 2);
}));

test('a paired session expires after 72 idle hours and after 14 days, and then reads as unpaired', async () => {
    let clock = 1_000_000;
    await withConsole({ appOptions: { now: () => clock } }, async ({ port, sources }) => {
        const idle = await pairBrowser(port);
        const busy = await pairBrowser(port);
        clock += 72 * HOUR - 1;
        assert.equal((await session(port, busy.headers)).status, 200);
        clock += 1;
        const expired = await session(port, idle.headers);
        assert.equal(expired.status, 401);
        assert.equal(expired.body.error.kind, 'unpaired');
        assert.equal((await post(port, ANSWER_PATH, idle.headers, ANSWER)).status, 401, 'an idle session cannot write');
        for (let step = 0; step < 3; step++) {
            clock += 70 * HOUR;
            assert.equal((await session(port, busy.headers)).status, 200, `in use, step ${step}`);
        }
        clock = 1_000_000 + 14 * 24 * HOUR;
        assert.equal((await post(port, ANSWER_PATH, busy.headers, ANSWER)).status, 401, 'no session outlives 14 days');
        assert.deepEqual(writes(sources), []);
    });
});

test('an expired pairing code is refused', async () => {
    let clock = 1_000_000;
    await withConsole({ appOptions: { now: () => clock } }, async ({ port }) => {
        const expired = (await issue(port)).body.code;
        clock += 120_000;
        assert.equal((await exchange(port, expired)).body.error.kind, 'pairing');
        const current = (await issue(port)).body.code;
        clock += 119_000;
        assert.equal((await exchange(port, current)).status, 200, 'a code works within its lifetime');
    });
});

test('a paired page answers; its cookie is bound to this console start', async () => {
    const first = await startConsole();
    let pairedHeaders;
    try {
        pairedHeaders = (await pairBrowser(first.port)).headers;
        const answered = await rawRequest(first.port, { path: ANSWER_PATH, method: 'POST', headers: { ...pairedHeaders, ...json }, body: ANSWER });
        assert.equal(answered.status, 200, answered.text);
        assert.equal(writes(first.sources).length, 1);
    } finally { await first.close(); }
    const second = await startConsole();
    try {
        const cookie = pairedHeaders.Cookie.replace(`factory_console_${first.port}`, `factory_console_${second.port}`);
        const write = await rawRequest(second.port, { path: ANSWER_PATH, method: 'POST', headers: { ...pairedHeaders, ...pageHeaders(second.port), Cookie: cookie, ...json }, body: ANSWER });
        assert.equal(write.status, 401, 'another console start knows no such session');
        // The page's reload check after a restart: it must pair again.
        const reload = await session(second.port, { ...pairedHeaders, ...pageHeaders(second.port), Cookie: cookie });
        assert.equal(reload.status, 401, reload.text);
        assert.equal(reload.body.error.kind, 'unpaired');
        assert.equal(writes(second.sources).length, 0);
    } finally { await second.close(); }
});

test('only an identity that may write can pair or write', async () => {
    await withConsole({ appOptions: { writeIdentity: () => false } }, async ({ port }) => {
        assert.equal((await issue(port)).body.error.kind, 'identity');
        assert.equal((await exchange(port, '0'.repeat(32))).body.error.kind, 'identity');
        const write = await rawRequest(port, { path: ANSWER_PATH, method: 'POST', headers: { ...pageHeaders(port), ...json }, body: ANSWER });
        assert.equal(write.body.error.kind, 'identity');
    });
});
