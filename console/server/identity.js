// Request identity: every request passes through these resolvers before routing.
//
// A resolver returns { identity } to accept the request, { reject } to refuse
// it, or null to leave the decision to the next resolver. A request no
// resolver accepts is refused.
//
// Today only direct loopback requests are accepted. HOOK FOR PHONE ACCESS: the
// phone access task adds a resolver before `directLoopbackResolver` that
// accepts a request proxied to 127.0.0.1 only when its Tailscale-User-Login
// header equals the configured owner, and returns
// { identity: { kind: 'tailscale', login } }. Loopback is not an
// authentication: any local account or process can read what the console
// serves, so that task also needs a per-start secret or equivalent before a
// proxied request is trusted. Until then a request that
// carries any proxy header is refused, because a local proxy could be
// forwarding someone else's request.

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

export function createIdentityMiddleware({ port, resolvers = [directLoopbackResolver] }) {
    const context = Object.freeze({ port });
    return function identify(request) {
        for (const resolver of resolvers) {
            const result = resolver(request, context);
            if (result?.identity) return { ok: true, identity: result.identity };
            if (result?.reject) return { ok: false, reason: result.reject };
        }
        return { ok: false, reason: 'unidentified' };
    };
}
