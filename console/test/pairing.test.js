import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import test from 'node:test';
import { cookieValue, createPairing, MAX_SESSIONS, SESSION_IDLE_MS, SESSION_MAX_AGE_MS } from '../server/pairing.js';

const local = { kind: 'local', login: null };
const HOUR = 3_600_000;

function store({ clock = { now: 0 } } = {}) {
    // Repeatable values with letters in them, so an upper-cased code differs.
    let next = 0;
    const random = (bytes) => createHash('sha256').update(String(++next)).digest('hex').repeat(2).slice(0, bytes * 2);
    return createPairing({ port: 47800, random, now: () => clock.now, ttlMs: 120_000 });
}

const request = (cookie, identity = local) => ({ headers: { cookie: `other=1; ${cookie}` }, identity });
const pairOnce = (pairing) => {
    const paired = pairing.exchange(pairing.issue().code, local);
    return { cookie: paired.cookie.split(';')[0], token: paired.writeToken };
};
const reasonOf = (pairing, { cookie, token }, identity) => pairing.authorize(request(cookie, identity), token).reason ?? 'ok';

test('a pairing code works once and gives a strict HttpOnly cookie for this port', () => {
    const pairing = store();
    const { code, ttlSeconds } = pairing.issue();
    assert.match(code, /^[0-9a-f]{32}$/);
    assert.equal(ttlSeconds, 120);
    const paired = pairing.exchange(code, local);
    assert.match(paired.cookie, /^factory_console_47800=[0-9a-f]{64}; HttpOnly; SameSite=Strict; Path=\/$/);
    assert.match(paired.writeToken, /^[0-9a-f]{64}$/);
    assert.equal(pairing.exchange(code, local), null, 'a used code is refused');
    const cookie = paired.cookie.split(';')[0];
    assert.equal(pairing.authorize(request(cookie), paired.writeToken).session.writeToken, paired.writeToken);
    // The cookie alone, as a page on another 127.0.0.1 port sends it, authorizes nothing.
    for (const token of [undefined, '', '0'.repeat(64), paired.writeToken.toUpperCase()]) assert.equal(pairing.authorize(request(cookie), token).reason, 'token', `token ${token}`);
});

test('a session expires after 72 hours without an authorized request and after 14 days in any case', () => {
    assert.equal(SESSION_IDLE_MS, 72 * HOUR);
    assert.equal(SESSION_MAX_AGE_MS, 14 * 24 * HOUR);
    const clock = { now: 0 };
    const pairing = store({ clock });
    const idle = pairOnce(pairing);
    const busy = pairOnce(pairing);
    clock.now = 72 * HOUR - 1;
    assert.equal(reasonOf(pairing, busy), 'ok', 'a request just inside the idle limit');
    // Requests with the cookie but no token do not keep a session alive.
    assert.equal(reasonOf(pairing, { ...idle, token: undefined }), 'token');
    clock.now = 72 * HOUR;
    assert.equal(reasonOf(pairing, idle), 'unpaired', 'idle for 72 hours');
    assert.equal(reasonOf(pairing, idle), 'unpaired', 'an expired session stays gone');
    // A session used every 71 hours still ends 14 days after it was paired.
    while (clock.now + 71 * HOUR < SESSION_MAX_AGE_MS) {
        clock.now += 71 * HOUR;
        assert.equal(reasonOf(pairing, busy), 'ok', `in use at ${clock.now / HOUR} h`);
    }
    clock.now = SESSION_MAX_AGE_MS;
    assert.equal(reasonOf(pairing, busy), 'unpaired', '14 days after pairing');
    assert.equal(pairing.sessionCount, 0);
});

test('an expired, replaced or wrong code is refused, and an expired one is gone', () => {
    const clock = { now: 0 };
    const pairing = store({ clock });
    const expired = pairing.issue().code;
    clock.now = 120_000;
    assert.equal(pairing.exchange(expired, local), null);
    const replaced = pairing.issue().code;
    const current = pairing.issue().code;
    assert.equal(pairing.exchange(replaced, local), null, 'a newer code replaces an unused one');
    for (const wrong of ['', 'x'.repeat(32), current.toUpperCase(), `${current} `, 42, null]) assert.equal(pairing.exchange(wrong, local), null, `wrong ${wrong}`);
    clock.now += 119_999;
    assert.ok(pairing.exchange(current, local), 'a wrong guess does not spend the code');
});

test('sessions live in memory, per identity, and at most MAX_SESSIONS at a time', () => {
    const pairing = store();
    const sessions = [];
    for (let index = 0; index <= MAX_SESSIONS; index++) sessions.push(pairOnce(pairing));
    assert.equal(pairing.sessionCount, MAX_SESSIONS);
    assert.equal(reasonOf(pairing, sessions[0]), 'unpaired', 'the oldest session was dropped');
    assert.equal(reasonOf(pairing, sessions.at(-1)), 'ok');
    assert.equal(reasonOf(pairing, sessions.at(-1), { kind: 'tailscale', login: 'someone' }), 'unpaired', 'a session is bound to the identity that paired it');
    assert.equal(reasonOf(pairing, { cookie: 'factory_console_47800=not-hex', token: sessions.at(-1).token }), 'unpaired');
    assert.equal(pairing.authorize({ headers: {}, identity: local }, sessions.at(-1).token).reason, 'unpaired');
    assert.equal(reasonOf(store(), sessions.at(-1)), 'unpaired', 'another console start knows no session');
});

test('cookie values are read by exact name', () => {
    assert.equal(cookieValue('a=1; factory_console_47800=abc', 'factory_console_47800'), 'abc');
    assert.equal(cookieValue('factory_console_478000=abc', 'factory_console_47800'), null);
    assert.equal(cookieValue(undefined, 'x'), null);
});
