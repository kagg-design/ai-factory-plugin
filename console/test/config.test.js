import assert from 'node:assert/strict';
import test from 'node:test';
import { DEFAULT_PORT, loadTailscaleConfig, parseOwnerLogin, parsePort, parseTailnetHost, resolveConfig } from '../server/config.js';
import { createIdentityMiddleware, isConsoleHost } from '../server/identity.js';

test('the configuration refuses any bind address but 127.0.0.1', () => {
    for (const host of ['0.0.0.0', '::', 'localhost', '192.168.1.10', '']) {
        assert.throws(() => resolveConfig(['--host', host], {}), /binds 127\.0\.0\.1 only/);
    }
    assert.equal(resolveConfig([], {}).host, '127.0.0.1');
});

test('the port has a documented default and is validated', () => {
    assert.equal(DEFAULT_PORT, 47800);
    assert.equal(resolveConfig([], {}).port, 47800);
    assert.equal(resolveConfig([], { CLAUDE_FACTORY_CONSOLE_PORT: '48001' }).port, 48001);
    assert.equal(resolveConfig(['--port', '48002'], { CLAUDE_FACTORY_CONSOLE_PORT: '48001' }).port, 48002);
    for (const bad of ['0', '80', '65536', 'abc', '-1', '4.5']) assert.throws(() => parsePort(bad), /1024 to 65535/);
    assert.throws(() => resolveConfig(['--bind', 'x'], {}), /Unknown or incomplete/);
    assert.equal(resolveConfig([], { CLAUDE_FACTORY_CONSOLE_TOKEN: 'secret' }).token, 'secret', 'the token comes from the environment only');
});

test('only a direct loopback request naming this console is accepted', () => {
    const identify = createIdentityMiddleware({ port: 47800 });
    const request = (remoteAddress, headers = {}) => ({ socket: { remoteAddress }, headers: { host: '127.0.0.1:47800', ...headers } });
    assert.deepEqual(identify(request('10.0.0.5')), { ok: false, reason: 'not-loopback' });
    assert.deepEqual(identify(request('::1')), { ok: false, reason: 'not-loopback' });
    assert.deepEqual(identify(request('127.0.0.1')), { ok: true, identity: { kind: 'local', login: null } });
    assert.deepEqual(identify(request('::ffff:127.0.0.1')), { ok: true, identity: { kind: 'local', login: null } });
    assert.deepEqual(identify(request('127.0.0.1', { 'x-forwarded-for': '10.0.0.5' })), { ok: false, reason: 'proxied' });
    assert.deepEqual(identify(request('127.0.0.1', { host: 'evil.example.com:47800' })), { ok: false, reason: 'host' });
    assert.deepEqual(createIdentityMiddleware({ port: 1, resolvers: [] })(request('127.0.0.1')), { ok: false, reason: 'unidentified' });
    assert.equal(isConsoleHost('LOCALHOST:47800', 47800), true);
    assert.equal(isConsoleHost(undefined, 47800), false);
});

test('phone access needs an explicit owner login and this machine\'s ts.net name', () => {
    const secret = 'ab'.repeat(32);
    const file = (document) => () => JSON.stringify(document);
    const good = { schemaVersion: 1, ownerLogin: '  owner@example.test ', host: 'Laptop.Tail1234.ts.net.', pathSecret: secret };
    assert.deepEqual({ ...loadTailscaleConfig('t.json', file(good)) }, { ownerLogin: 'owner@example.test', host: 'laptop.tail1234.ts.net', pathSecret: secret });
    assert.equal(loadTailscaleConfig(null), null, 'not configured');
    assert.equal(loadTailscaleConfig('t.json', () => { throw Object.assign(new Error('gone'), { code: 'ENOENT' }); }), null);
    assert.equal(parseOwnerLogin('name@github'), 'name@github');
    for (const login of ['', 'owner', 'a b@c', '@example.test', 'owner@', 'a@b@c', undefined]) assert.throws(() => parseOwnerLogin(login), /owner login/, String(login));
    for (const host of ['laptop.ts.net', 'ts.net', 'laptop.tail1234.ts.net.evil', 'laptop.tail1234.example.com', '127.0.0.1', '-a.b.ts.net', 'a_b.c.ts.net']) {
        assert.throws(() => parseTailnetHost(host), /<machine>\.<tailnet>\.ts\.net/, host);
    }
    for (const [change, pattern] of [[{ schemaVersion: 2 }, /schemaVersion/], [{ pathSecret: 'short' }, /pathSecret/], [{ pathSecret: undefined }, /pathSecret/], [{ ownerLogin: '' }, /owner login/], [{ host: 'x' }, /ts\.net/]]) {
        assert.throws(() => loadTailscaleConfig('t.json', file({ ...good, ...change })), pattern);
    }
    assert.throws(() => loadTailscaleConfig('t.json', () => '{'), /not JSON/);
    assert.equal(resolveConfig(['--tailscale-file', 'x.json'], {}).tailscaleFile.endsWith('x.json'), true);
});