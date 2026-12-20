// Request identity: every request passes through these resolvers before routing.
//
// A resolver returns { identity } to accept the request, { reject } to refuse
// it, or null to leave the decision to the next resolver. A request no
// resolver accepts is refused.
//
// A resolver may also return a promise of such a result, and an accepted
// result may carry `url`: the request path to route instead of request.url.
//
// Direct loopback requests are accepted by `directLoopbackResolver`. Phone
// access through `tailscale serve` is the resolver in tailscale.js, placed
// before it when the owner configured it; it returns
// { identity: { kind: 'tailscale', login } } only with proof that the request
// came through tailscale serve. Loopback is not an authentication: any local
// account or process can read what the console serves, and could send any
// header. Without that resolver a request that carries any proxy header is
// refused, because a local proxy could be forwarding someone else's request.

export const PROXY_HEADERS = Object.freeze([
    'tailscale-user-login', 'tailscale-user-name', 'tailscale-user-profile-pic',
    'forwarded', 'x-forwarded-for', 'x-forwarded-host', 'x-forwarded-proto', 'x-real-ip',
]);

export function isLoopbackAddress(address) {
    return address === '127.0.0.1' || address === '::ffff:127.0.0.1';
}

// The Host header must name this console. A page on another site that resolves
// its own name to 127.0.0.1 (DNS rebinding) sends its own name and is refused.
export function isConsoleHost(hostHeader, port) {
    if (typeof hostHeader !== 'string') return false;
    const host = hostHeader.trim().toLowerCase();
    return host === `127.0.0.1:${port}` || host === `localhost:${port}`;
}

// A page on another site can still make the browser send a request with this
// console's Host (an <img>, a form, a fetch in no-cors mode). Browsers mark
// such a request with Sec-Fetch-Site and, for most kinds, Origin, so a request
// is refused when either names anything but this console. A request without
// both headers comes from a non-browser client on this machine.
export function crossSiteReason(headers, port) {
    const site = headers['sec-fetch-site'];
    if (site !== undefined && site !== 'same-origin' && site !== 'none') return 'cross-site';
    const origin = headers.origin;
    if (origin !== undefined && origin !== `http://127.0.0.1:${port}` && origin !== `http://localhost:${port}`) return 'origin';
    return null;
}

// The phone access resolver, placed before this one, must make its own Origin
// check for its proxied host name.
export function directLoopbackResolver(request, context) {
    if (!isLoopbackAddress(request.socket?.remoteAddress)) return { reject: 'not-loopback' };
    if (PROXY_HEADERS.some((name) => name in request.headers)) return { reject: 'proxied' };
    if (!isConsoleHost(request.headers.host, context.port)) return { reject: 'host' };
    const crossSite = crossSiteReason(request.headers, context.port);
    if (crossSite) return { reject: crossSite };
    return { identity: { kind: 'local', login: null } };
}

// Which identities may write (an answer, GO, reject) from a paired page: a
// direct loopback request, and with phone access ({ ownerLogin, host } from
// tailscale.json) the configured owner through tailscale serve. Either still
// needs the paired cookie and its write token: the identity alone writes
// nothing. Only the local identity asks for a pairing code (app.js).
export function canWrite(identity, phone = null) {
    if (identity?.kind === 'local') return true;
    return identity?.kind === 'tailscale' && typeof phone?.ownerLogin === 'string' && identity.login === phone.ownerLogin;
}

// The Origin a write of that identity must carry: the console's own page on
// 127.0.0.1, or on the phone the ts.net page that tailscale serve publishes.
export function writeOrigins(port, identity = { kind: 'local' }, phone = null) {
    if (identity?.kind === 'tailscale') return phone?.host ? [`https://${phone.host}`] : [];
    return [`http://127.0.0.1:${port}`, `http://localhost:${port}`];
}

// A write must come from the console's own page in a browser, which sends
// Origin on every POST and Sec-Fetch-Site on every request. A client that
// sends neither (curl, a script, a worker shell) is refused for writes.
export function browserWriteReason(headers, origins) {
    if (typeof headers.origin !== 'string' || !origins.includes(headers.origin)) return 'origin-required';
    if (headers['sec-fetch-site'] !== 'same-origin') return 'fetch-site-required';
    return null;
}

export function createIdentityMiddleware({ port, resolvers = [directLoopbackResolver] }) {
    const context = Object.freeze({ port });
    const decide = (result) => {
        if (result?.identity) return result.url === undefined ? { ok: true, identity: result.identity } : { ok: true, identity: result.identity, url: result.url };
        if (result?.reject) return { ok: false, reason: result.reject };
        return null;
    };
    // Synchronous while every resolver is; a promise once one returns a promise.
    function from(index, request) {
        for (let next = index; next < resolvers.length; next++) {
            const result = resolvers[next](request, context);
            if (typeof result?.then === 'function') return result.then((settled) => decide(settled) ?? from(next + 1, request));
            const decision = decide(result);
            if (decision) return decision;
        }
        return { ok: false, reason: 'unidentified' };
    }
    return function identify(request) {
        return from(0, request);
    };
}
