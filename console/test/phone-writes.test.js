import assert from 'node:assert/strict';
import test from 'node:test';
import { canWrite, directLoopbackResolver, writeOrigins } from '../server/identity.js';
import { createPhoneAccess } from '../server/tailscale.js';
import { pageHeaders, pairBrowser, rawRequest, startConsole } from './helpers.js';

// Writes from the phone: the owner through tailscale serve, with the same
// paired cookie and write token as on the laptop, and a code only the owner's
// terminal asks for (docs/dev/CONSOLE-PHONE.md, "Answers from the phone").
const HOST = 'laptop.tail1234.ts.net';
const OWNER = 'owner@example.test';
const SECRET = 'c'.repeat(64);
const SERVICE_PID = 4321;
const SERVICE = `SERVICE_NAME: Tailscale\r\n        STATE              : 4  RUNNING\r\n        PID                : ${SERVICE_PID}\r\n`;
const SELF = { BackendState: 'Running', Self: { DNSName: `${HOST}.`, TailscaleIPs: ['100.101.102.103'] } };
const json = { 'Content-Type': 'application/json' };
const ANSWER_PATH = '/api/factories/example-0a1b2c3d/questions/qr-1f0c9a2b3c4d5e6f/answer';
const ANSWER = JSON.stringify({ answers: [{ number: 1, choice: 'yes' }, { number: 2, choice: 'no' }], expectedVersion: '2026-12-19T10:05:00.0000000Z' });

// A console with phone access on; `phone` is what main.js passes from tailscale.json.
async function withPhoneConsole(body, { phone = { ownerLogin: OWNER, host: HOST }, launchers = null } = {}) {
    const ports = [];
    let access = null;
    const consoleApp = await startConsole({
        identityResolvers: [(request, context) => access.resolver(request, context), directLoopbackResolver],
        onConnection: (socket) => { ports.push(socket.remotePort); access.onConnection(socket); },
        tailscaleState: () => access.state(),
        appOptions: { phone, launchers },
    });
    const { port } = consoleApp;
    const serve = { TCP: { 443: { HTTPS: true } }, Web: { [`${HOST}:443`]: { Handlers: { '/': { Proxy: `http://127.0.0.1:${port}/${SECRET}` } } } } };
    const run = async (file, args) => {
        if (file === 'netstat') return ports.map((client) => `  TCP    127.0.0.1:${client}    127.0.0.1:${port}    ESTABLISHED     ${SERVICE_PID}`).join('\r\n');
        if (file === 'sc') return SERVICE;
        return JSON.stringify(args[0] === 'serve' ? serve : SELF);
    };
    access = createPhoneAccess({ config: { ownerLogin: OWNER, host: HOST, pathSecret: SECRET }, port, run, tailscale: 'tailscale', platform: 'win32' });
    await access.refresh();
    try { await body(consoleApp); } finally { await consoleApp.close(); }
}

// What the phone's page sends through tailscale serve: the secret in front of the path.
const PHONE_PAGE = { host: HOST, 'tailscale-user-login': OWNER, 'x-forwarded-for': '100.64.0.7', 'x-forwarded-host': HOST, 'x-forwarded-proto': 'https', origin: `https://${HOST}`, 'sec-fetch-site': 'same-origin' };
const phone = (port, path, { method = 'POST', headers = {}, body = null } = {}) =>
    // A header given as undefined is left out.
    rawRequest(port, { path: `/${SECRET}${path}`, method, headers: Object.fromEntries(Object.entries({ ...PHONE_PAGE, ...headers }).filter(([, value]) => value !== undefined)), body });
const issue = (port, body, headers = {}) => rawRequest(port, { path: '/api/console/pairing', method: 'POST', headers: { 'X-Console-Token': 'test-token', ...(body === undefined ? {} : json), ...headers }, body: body === undefined ? null : JSON.stringify(body) });
const exchangeOnPhone = (port, code) => phone(port, '/api/console/pair', { headers: json, body: JSON.stringify({ code }) });
const writes = (sources) => sources.calls.filter(([name]) => name === 'answer' || name === 'decide');

test('an unpaired phone reads the inbox and cannot write', () => withPhoneConsole(async ({ port, sources }) => {
    assert.equal((await phone(port, '/api/inbox', { method: 'GET' })).status, 200, 'the phone reads as before');
    const write = await phone(port, ANSWER_PATH, { headers: { ...json, 'X-Console-Write-Token': '0'.repeat(64) }, body: ANSWER });
    assert.equal(write.status, 401, write.text);
    assert.equal(write.body.error.kind, 'unpaired');
    assert.match(write.body.error.message, /factory console pair --phone/);
    assert.deepEqual(writes(sources), []);
}));

test('a phone request can neither ask for a pairing code nor spend a code meant for the laptop', () => withPhoneConsole(async ({ port, sources }) => {
    // Even with the shutdown token, which a phone never has.
    for (const body of [undefined, { target: 'phone' }]) {
        const asked = await phone(port, '/api/console/pairing', { headers: { 'X-Console-Token': 'test-token', ...(body ? json : {}) }, body: body ? JSON.stringify(body) : null });
        assert.equal(asked.status, 403, asked.text);
        assert.equal(asked.body.error.kind, 'identity');
    }
    const local = (await issue(port)).body;
    assert.equal(local.target, 'local');
    const spent = await exchangeOnPhone(port, local.code);
    assert.equal(spent.status, 403, spent.text);
    assert.equal(spent.body.error.kind, 'pairing');
    assert.equal(spent.headers['set-cookie'], undefined);
    // A phone code is not spent on the laptop either, and is gone after the try.
    const forPhone = (await issue(port, { target: 'phone' })).body;
    const onLaptop = await rawRequest(port, { path: '/api/console/pair', method: 'POST', headers: { ...pageHeaders(port), ...json }, body: JSON.stringify({ code: forPhone.code }) });
    assert.equal(onLaptop.status, 403);
    assert.equal((await exchangeOnPhone(port, forPhone.code)).status, 403, 'a code works for one try only');
    assert.deepEqual(writes(sources), []);
}));

test('a paired phone can wake a chat but cannot pose as the desktop launcher', () => withPhoneConsole(async ({ port }) => {
    const path = '/api/factories/example-0a1b2c3d/launch';
    const body = JSON.stringify({ action: 'chat' });
    assert.equal((await phone(port, path, { headers: json, body })).status, 401);
    const issued = await issue(port, { target: 'phone' });
    const paired = await exchangeOnPhone(port, issued.body.code);
    const headers = { ...json, Cookie: paired.headers['set-cookie'][0].split(';')[0], 'X-Console-Write-Token': paired.body.writeToken };
    const result = await phone(port, path, { headers, body });
    assert.deepEqual(result.body, { id: 'example-0a1b2c3d', action: 'chat', local: false });
}, { launchers: { perform: (id, { action }, local) => ({ status: 200, body: { id, action, local } }) } }));

test('a phone paired from the owner terminal answers on the stripped path with a Secure cookie', () => withPhoneConsole(async ({ port, sources }) => {
    const issued = await issue(port, { target: 'phone' });
    assert.equal(issued.status, 200, issued.text);
    assert.equal(issued.body.url, `https://${HOST}/#/pair?code=${issued.body.code}`);
    assert.doesNotMatch(issued.body.url, new RegExp(SECRET), 'the link holds no path secret');
    assert.equal(issued.body.ttlSeconds, 600);
    const paired = await exchangeOnPhone(port, issued.body.code);
    assert.equal(paired.status, 200, paired.text);
    const setCookie = paired.headers['set-cookie'][0];
    assert.match(setCookie, new RegExp(`^factory_console_${port}=[0-9a-f]{64}; HttpOnly; SameSite=Strict; Path=/; Secure$`));
    const cookie = setCookie.split(';')[0];
    const proof = { Cookie: cookie, 'X-Console-Write-Token': paired.body.writeToken };
    assert.equal((await phone(port, '/api/console/session', { headers: { ...json, ...proof }, body: '{}' })).status, 200);
    const answered = await phone(port, ANSWER_PATH, { headers: { ...json, ...proof }, body: ANSWER });
    assert.equal(answered.status, 200, answered.text);
    assert.equal(writes(sources).length, 1);
    assert.equal(writes(sources)[0][1].recordId, 'qr-1f0c9a2b3c4d5e6f');
    // The same proof without the secret prefix is not a phone request at all.
    const unproxied = await rawRequest(port, { path: ANSWER_PATH, method: 'POST', headers: { ...PHONE_PAGE, ...json, ...proof }, body: ANSWER });
    assert.equal(unproxied.status, 403);
    // The phone's session is bound to the owner's Tailscale identity: the laptop cannot use it.
    const local = await rawRequest(port, { path: ANSWER_PATH, method: 'POST', headers: { ...pageHeaders(port), ...json, ...proof }, body: ANSWER });
    assert.equal(local.status, 401, local.text);
    assert.equal(writes(sources).length, 1);
}));

test('a paired phone cannot remove an old factory record', () => withPhoneConsole(async ({ port, sources }) => {
    const paired = await exchangeOnPhone(port, (await issue(port, { target: 'phone' })).body.code);
    const proof = { Cookie: paired.headers['set-cookie'][0].split(';')[0], 'X-Console-Write-Token': paired.body.writeToken };
    const removal = await phone(port, '/api/factories/old-55667788/remove-record', { headers: { ...json, ...proof }, body: JSON.stringify({ folder: 'C:\\FactoryRuntime\\projects\\old-55667788' }) });
    assert.equal(removal.status, 403, removal.text);
    assert.equal(removal.body.error.kind, 'local-only');
    assert.deepEqual(sources.calls.filter(([name]) => name === 'remove-record'), []);
}));

test('a laptop pairing does not let the phone write, and phone writes need the ts.net page origin', () => withPhoneConsole(async ({ port, sources }) => {
    const laptop = await pairBrowser(port);
    assert.doesNotMatch(laptop.setCookie, /Secure/, 'the laptop page is plain HTTP on 127.0.0.1');
    const borrowed = await phone(port, ANSWER_PATH, { headers: { ...json, Cookie: laptop.cookie, 'X-Console-Write-Token': laptop.token }, body: ANSWER });
    assert.equal(borrowed.status, 401, borrowed.text);
    const issued = (await issue(port, { target: 'phone' })).body;
    const fromScript = await phone(port, '/api/console/pair', { headers: { ...json, origin: undefined, 'sec-fetch-site': undefined }, body: JSON.stringify({ code: issued.code }) });
    assert.equal(fromScript.status, 403);
    assert.equal(fromScript.body.error.kind, 'browser-required');
    assert.deepEqual(writes(sources), []);
}));

test('a phone code needs phone access, and the pairing body is validated', async () => {
    const consoleApp = await startConsole();
    try {
        const off = await issue(consoleApp.port, { target: 'phone' });
        assert.equal(off.status, 409, off.text);
        assert.equal(off.body.error.kind, 'phone-off');
        for (const body of [{ target: 'tablet' }, { target: 'phone', extra: 1 }, ['phone'], 'phone']) {
            const bad = await issue(consoleApp.port, body);
            assert.equal(bad.status, 400, `${JSON.stringify(body)}: ${bad.text}`);
        }
        const plain = await rawRequest(consoleApp.port, { path: '/api/console/pairing', method: 'POST', headers: { 'X-Console-Token': 'test-token', 'Content-Type': 'text/plain' }, body: 'phone' });
        assert.equal(plain.status, 415);
        assert.equal((await issue(consoleApp.port, { target: 'local' })).body.target, 'local');
    } finally { await consoleApp.close(); }
});

test('canWrite admits the local page and only the configured Tailscale owner', () => {
    const config = { ownerLogin: OWNER, host: HOST };
    assert.equal(canWrite({ kind: 'local' }), true);
    assert.equal(canWrite({ kind: 'local' }, config), true);
    assert.equal(canWrite({ kind: 'tailscale', login: OWNER }, config), true);
    assert.equal(canWrite({ kind: 'tailscale', login: 'other@example.test' }, config), false, 'another login of the tailnet');
    assert.equal(canWrite({ kind: 'tailscale', login: OWNER.toUpperCase() }, config), false, 'the login is compared exactly');
    assert.equal(canWrite({ kind: 'tailscale', login: OWNER }, null), false, 'phone access off');
    assert.equal(canWrite({ kind: 'tailscale', login: OWNER }, {}), false, 'no owner configured');
    assert.equal(canWrite({ kind: 'tailscale' }, { ownerLogin: undefined }), false, 'no login on either side');
    assert.equal(canWrite({ kind: 'funnel', login: OWNER }, config), false);
    assert.equal(canWrite(null, config), false);
});

test('writeOrigins is the 127.0.0.1 page locally and the ts.net page for the phone, else nothing', () => {
    assert.deepEqual(writeOrigins(47800), ['http://127.0.0.1:47800', 'http://localhost:47800']);
    assert.deepEqual(writeOrigins(47800, { kind: 'local' }, { ownerLogin: OWNER, host: HOST }), ['http://127.0.0.1:47800', 'http://localhost:47800']);
    assert.deepEqual(writeOrigins(47800, { kind: 'tailscale', login: OWNER }, { ownerLogin: OWNER, host: HOST }), [`https://${HOST}`]);
    assert.deepEqual(writeOrigins(47800, { kind: 'tailscale', login: 'other@example.test' }, { ownerLogin: OWNER, host: HOST }), [`https://${HOST}`], 'canWrite, not the origin, refuses another login');
    assert.deepEqual(writeOrigins(47800, { kind: 'tailscale', login: OWNER }, null), [], 'phone access off');
    assert.deepEqual(writeOrigins(47800, { kind: 'tailscale', login: OWNER }, { ownerLogin: OWNER, host: '' }), [], 'no host');
});

test('a paired phone still needs its own write token, and a spent phone code is not spent again', () => withPhoneConsole(async ({ port, sources }) => {
    const issued = (await issue(port, { target: 'phone' })).body;
    const paired = await exchangeOnPhone(port, issued.code);
    assert.equal(paired.status, 200, paired.text);
    const cookie = paired.headers['set-cookie'][0].split(';')[0];
    for (const token of [undefined, '0'.repeat(64), paired.body.writeToken.slice(0, -1), `${paired.body.writeToken}0`]) {
        const write = await phone(port, ANSWER_PATH, { headers: { ...json, Cookie: cookie, 'X-Console-Write-Token': token }, body: ANSWER });
        assert.equal(write.status, 403, `${token === undefined ? 'missing' : 'wrong'} token: ${write.text}`);
        assert.equal(write.body.error.kind, 'token');
    }
    // Replaying the code that already paired this phone: no second session and no cookie.
    const replayed = await exchangeOnPhone(port, issued.code);
    assert.equal(replayed.status, 403, replayed.text);
    assert.equal(replayed.body.error.kind, 'pairing');
    assert.equal(replayed.headers['set-cookie'], undefined);
    assert.equal(replayed.body.writeToken, undefined);
    assert.deepEqual(writes(sources), []);
    const answered = await phone(port, ANSWER_PATH, { headers: { ...json, Cookie: cookie, 'X-Console-Write-Token': paired.body.writeToken }, body: ANSWER });
    assert.equal(answered.status, 200, 'the first pairing still holds after the refused replay');
    assert.equal(writes(sources).length, 1);
}));
