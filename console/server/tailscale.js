// Phone access through `tailscale serve` (docs/dev/CONSOLE-PHONE.md).
//
// The owner runs `tailscale serve --bg --https=443 http://127.0.0.1:<port>/<secret>`.
// tailscaled then accepts HTTPS on https://<machine>.<tailnet>.ts.net for the
// owner's tailnet only and proxies each request to the console on loopback,
// with the secret in front of the path. What Tailscale documents:
//
// - tailscale.com/kb/1312/serve, "Identity headers": Serve "adds a few
//   [Tailscale identity] headers to the request sent to your backend":
//   Tailscale-User-Login, Tailscale-User-Name and Tailscale-User-Profile-Pic.
//   "If Serve finds the following headers on an incoming request, it will
//   remove them for security reasons, to avoid header spoofing." "Funnel
//   traffic, which is publicly available, does not include identity headers",
//   and they "are not populated for traffic originating from tagged devices".
// - tailscale.com/docs/reference/tailscale-cli/serve: the target may be
//   "a full URL including a path"; "only http://127.0.0.1 is supported for
//   proxies"; `tailscale serve status --json` prints the configuration.
// - Not in the documentation, from the source (ipn/ipnlocal/serve.go,
//   addTailscaleIdentityHeaders and addProxyForwardedHeaders): Funnel requests
//   carry `Tailscale-Funnel-Request: ?1`, X-Forwarded-For is set to the
//   requester's address, and the original Host is kept.
//
// The headers alone prove nothing: any local process can send them to
// 127.0.0.1. A proxied request is accepted only when all of these hold, the
// cheap ones first, so a request that fails one starts no child process:
// 1. its path starts with the secret, which only the owner's tailscale.json
//    and tailscaled's serve configuration hold (compared in constant time and
//    removed before routing);
// 2. it carries no Tailscale-Funnel-Request header, and the serve state the
//    monitor read (tailscale-state.js) is known, current, serves this port,
//    exposes it through no Funnel and no raw TCP forward, and names this
//    machine as the configured ts.net host;
// 3. Tailscale-User-Login equals the configured owner exactly after trimming
//    (case-sensitive: no part of the login is folded); Host is the configured
//    ts.net name; Sec-Fetch-Site and Origin name it or are absent;
// 4. X-Forwarded-For is one address that is not loopback and not one of this
//    machine's own tailnet addresses: a request from this machine to its own
//    ts.net name would carry the owner's login;
// 5. the TCP connection was opened by the Tailscale service process
//    (tailscale-proof.js). Unknown means refused.
//
// Residual risk (docs/dev/CONSOLE-PHONE.md, "Limits"): tailscaled's local API
// can also dial an address for a client (LocalAPI `dial`, used by
// `tailscale nc`), so another Windows account that tailscaled lets use that
// API may be able to have tailscaled itself open the connection. Such an account already reads everything the console serves
// through 127.0.0.1. That is why the tailscale identity never gets more rights
// than the local one, and why its proof alone writes nothing: an answer, GO or
// reject from the phone also needs the cookie and write token of a pairing that
// only `factory console pair --phone` in the owner's own terminal starts.
// The shutdown route and the pairing codes accept the local identity only.

import { timingSafeEqual } from 'node:crypto';
import net from 'node:net';
import { isLoopbackAddress, PROXY_HEADERS } from './identity.js';
import { createConnectionProof, defaultTailscaleExe, runProgram } from './tailscale-proof.js';
import { createServeMonitor, serveBlockReason } from './tailscale-state.js';

const TAILSCALE_HEADERS = Object.freeze([...PROXY_HEADERS.filter((name) => name.startsWith('tailscale-')), 'tailscale-funnel-request', 'tailscale-headers-info', 'tailscale-app-capabilities']);

// Splits `/<secret>/rest?query` into the rest, compared in constant time; null when it does not start with the secret.
export function stripSecretPath(url, secret) {
    const match = /^\/([^/?#]*)(.*)$/s.exec(typeof url === 'string' ? url : '');
    if (!match || !secret) return null;
    const given = Buffer.from(match[1]);
    const expected = Buffer.from(secret);
    if (given.length !== expected.length || !timingSafeEqual(given, expected)) return null;
    const rest = match[2];
    return rest.startsWith('/') ? rest : `/${rest}`;
}

function isTailnetHost(value, host) {
    if (typeof value !== 'string') return false;
    const text = value.trim().toLowerCase();
    return text === host || text === `${host}:443`;
}

function sourceReason(value, state) {
    const text = typeof value === 'string' ? value.trim() : '';
    if (!net.isIP(text)) return 'forwarded-for';
    const address = text.toLowerCase().replace(/^::ffff:/, '');
    if (/^127\./.test(address) || address === '::1' || state.selfAddresses.some((own) => own.toLowerCase() === address)) return 'self-origin';
    return null;
}

export function createTailscaleResolver({ config, monitor, proof }) {
    return function tailscaleResolver(request) {
        const headers = request.headers;
        const path = stripSecretPath(request.url, config.pathSecret);
        // Without the secret a request is the loopback resolver's, which refuses any proxy header.
        if (path === null) return TAILSCALE_HEADERS.some((name) => name in headers) ? { reject: 'proxy-proof' } : null;
        if (!isLoopbackAddress(request.socket?.remoteAddress)) return { reject: 'not-loopback' };
        if ('tailscale-funnel-request' in headers) return { reject: 'funnel' };
        const state = monitor.current();
        const blocked = serveBlockReason(state, config.host);
        if (blocked) return { reject: blocked };
        const login = typeof headers['tailscale-user-login'] === 'string' ? headers['tailscale-user-login'].trim() : '';
        if (!login) return { reject: 'tailscale-login-missing' };
        if (login !== config.ownerLogin) return { reject: 'tailscale-login' };
        if (!isTailnetHost(headers.host, config.host)) return { reject: 'host' };
        if ('x-forwarded-host' in headers && !isTailnetHost(headers['x-forwarded-host'], config.host)) return { reject: 'host' };
        const site = headers['sec-fetch-site'];
        if (site !== undefined && site !== 'same-origin' && site !== 'none') return { reject: 'cross-site' };
        if (headers.origin !== undefined && headers.origin !== `https://${config.host}`) return { reject: 'origin' };
        const source = sourceReason(headers['x-forwarded-for'], state);
        if (source) return { reject: source };
        return proof(request.socket).then((reason) => (reason ? { reject: reason } : { identity: { kind: 'tailscale', login }, url: path }));
    };
}

// Everything phone access adds to the console, for main.js. `config` is the
// validated tailscale.json (config.js): { ownerLogin, host, pathSecret }.
export function createPhoneAccess({ config, port, run = runProgram, tailscale = defaultTailscaleExe(), platform = process.platform, log = () => {} }) {
    const monitor = createServeMonitor({ port, run, tailscale, log });
    const proof = createConnectionProof({ port, monitor, run, platform });
    return {
        resolver: createTailscaleResolver({ config, monitor, proof }),
        onConnection: proof.track,
        // For /api/health and `factory console status`; never the secret.
        state() {
            const current = monitor.current();
            const read = current.ok ? { serving: current.serving, funnel: current.funnel, tcpForward: current.tcpForward, running: current.running, dnsName: current.dnsName } : { error: current.error ?? null };
            return { configured: true, ownerLogin: config.ownerLogin, host: config.host, checkedAt: current.checkedAt, blocked: serveBlockReason(current, config.host), ...read };
        },
        refresh: () => monitor.refresh(),
        start: () => monitor.start(),
        close: () => monitor.close(),
    };
}
