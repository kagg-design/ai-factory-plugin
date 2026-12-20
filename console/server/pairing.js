// Browser pairing for the console's writes (docs/dev/CONSOLE.md, "Writes and
// pairing"). `factory console pair` asks the running service for a one-time
// code with the shutdown token; the page at #/pair?code=<code> exchanges it
// once for an HttpOnly, SameSite=Strict session cookie and a write token that
// it sends in X-Console-Write-Token. The write token is given out only in that
// one answer: the browser sends the cookie to every port of 127.0.0.1 (a
// `factory preview` app too), so the cookie alone never yields it. The service
// keeps codes, sessions and write tokens only in its memory and writes none of
// them to disk; a restart unpairs every browser. The paired page itself keeps
// its write token in its browser's localStorage (console/ui/src/pairing-store.js).
//
// A code is issued for one target: `local`, exchanged only by a direct
// 127.0.0.1 page, or `phone`, exchanged only by the owner's page through
// tailscale serve, whose cookie is also Secure. Only `factory console pair`
// in the owner's terminal asks for either; a phone request never does.

import { createHash, randomBytes, timingSafeEqual } from 'node:crypto';

export const PAIRING_TTL_MS = 120_000;
export const MAX_SESSIONS = 16;
// A session expires after this long without a request it authorized, and after
// SESSION_MAX_AGE_MS in any case.
export const SESSION_IDLE_MS = 72 * 3_600_000;
export const SESSION_MAX_AGE_MS = 14 * 86_400_000;
// A phone code is typed or copied on the phone, so it lives longer; only the
// owner's page through tailscale serve can spend it.
export const PHONE_PAIRING_TTL_MS = 600_000;
// Which request identity may spend a code of each target.
const TARGET_KIND = Object.freeze({ local: 'local', phone: 'tailscale' });
const CODE = /^[0-9a-f]{32}$/;
const SESSION = /^[0-9a-f]{64}$/;

export function sameSecret(expected, given) {
    if (!expected || typeof given !== 'string') return false;
    const a = Buffer.from(expected);
    const b = Buffer.from(given);
    return a.length === b.length && timingSafeEqual(a, b);
}

const digest = (value) => createHash('sha256').update(value).digest('hex');

// The value of one cookie in a Cookie header, or null.
export function cookieValue(header, name) {
    if (typeof header !== 'string') return null;
    for (const part of header.split(';')) {
        const index = part.indexOf('=');
        if (index > 0 && part.slice(0, index).trim() === name) return part.slice(index + 1).trim();
    }
    return null;
}

const sameIdentity = (a, b) => a?.kind === b?.kind && (a?.login ?? null) === (b?.login ?? null);

export function createPairing({ port, now = Date.now, ttlMs = PAIRING_TTL_MS, idleMs = SESSION_IDLE_MS, maxAgeMs = SESSION_MAX_AGE_MS,
    random = (bytes) => randomBytes(bytes).toString('hex') }) {
    // The port keeps the cookies of two consoles on one machine apart.
    const cookieName = `factory_console_${port}`;
    let pending = null;
    // Keyed by the SHA-256 of the cookie value, so a lookup leaks nothing about it.
    const sessions = new Map();

    return {
        cookieName,

        // A new code replaces an unused earlier one, of either target.
        issue({ target = 'local', ttl = ttlMs } = {}) {
            if (!(target in TARGET_KIND)) throw new Error(`Unknown pairing target ${JSON.stringify(target)}.`);
            pending = { code: random(16), target, expiresAt: now() + ttl };
            return { code: pending.code, target, expiresAt: new Date(pending.expiresAt).toISOString(), ttlSeconds: Math.round(ttl / 1000) };
        },

        // A used, expired, replaced or wrong code returns null, and so does a
        // code exchanged by an identity of another target. The right code
        // works once, also when it has expired: it is gone after either answer.
        exchange(code, identity) {
            const current = pending;
            if (!current || typeof code !== 'string' || !CODE.test(code) || !sameSecret(current.code, code)) return null;
            pending = null;
            if (now() >= current.expiresAt || identity?.kind !== TARGET_KIND[current.target]) return null;
            const id = random(32);
            const writeToken = random(32);
            const at = now();
            sessions.set(digest(id), { writeToken, identity: { kind: identity?.kind ?? null, login: identity?.login ?? null }, pairedAt: at, lastSeenAt: at });
            while (sessions.size > MAX_SESSIONS) sessions.delete(sessions.keys().next().value);
            // The phone page is served over HTTPS: its cookie never travels over plain HTTP.
            const secure = current.target === 'phone' ? '; Secure' : '';
            return { writeToken, cookie: `${cookieName}=${id}; HttpOnly; SameSite=Strict; Path=/${secure}` };
        },

        // A request with the paired cookie of the same identity and that
        // session's write token: { session }, or { reason } 'unpaired' (no such
        // live session) or 'token' (a missing or wrong token). Only an
        // authorized request keeps the session alive; an expired one is gone.
        authorize(request, writeToken) {
            const id = cookieValue(request.headers.cookie, cookieName);
            if (!id || !SESSION.test(id)) return { reason: 'unpaired' };
            const key = digest(id);
            const found = sessions.get(key);
            if (!found || !sameIdentity(found.identity, request.identity)) return { reason: 'unpaired' };
            const at = now();
            if (at - found.lastSeenAt >= idleMs || at - found.pairedAt >= maxAgeMs) {
                sessions.delete(key);
                return { reason: 'unpaired' };
            }
            if (!sameSecret(found.writeToken, writeToken)) return { reason: 'token' };
            found.lastSeenAt = at;
            return { session: found };
        },

        get sessionCount() { return sessions.size; },
    };
}
