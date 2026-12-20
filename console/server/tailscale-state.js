// The Tailscale state that phone access depends on (docs/dev/CONSOLE-PHONE.md):
// the serve configuration, this machine's own tailnet name and addresses, and
// the PID of the Windows service "Tailscale" (tailscaled, LocalSystem).
//
// The monitor reads them at start and then once a minute, three short child
// processes per read, and never per request. Anything it cannot read or does
// not recognise makes the state unknown, and an unknown or stale state refuses
// every proxied request (fail closed).

import net from 'node:net';

export const SERVICE_NAME = 'Tailscale';

function isObject(value) {
    return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function entries(value, name) {
    if (value === undefined || value === null) return [];
    if (!isObject(value)) throw new Error(`serve configuration: ${name} is not an object`);
    return Object.entries(value);
}

// True when a proxy or TCP forward target reaches this port on any host.
export function targetsPort(target, port) {
    if (typeof target !== 'string') return false;
    const text = target.trim();
    if (/^\d+$/.test(text)) return Number(text) === port;
    const match = /^(?:[a-z][a-z0-9+.-]*:\/\/)?(?:\[[^\]]*\]|[^/:?#[\]]*)(?::(\d+))?/i.exec(text);
    return Boolean(match?.[1]) && Number(match[1]) === port;
}

// Reads `tailscale serve status --json` (ipn.ServeConfig: TCP, Web,
// AllowFunnel, Foreground and Services). Any shape it does not know is an error.
export function analyzeServeConfig(config, port) {
    if (!isObject(config)) throw new Error('serve configuration is not an object');
    const configs = [config];
    for (let index = 0; index < configs.length; index++) {
        for (const [, nested] of [...entries(configs[index].Foreground, 'Foreground'), ...entries(configs[index].Services, 'Services')]) {
            if (!isObject(nested)) throw new Error('serve configuration: a nested configuration is not an object');
            configs.push(nested);
        }
    }
    const served = new Set();
    const forwardedPorts = new Set();
    const funnel = new Set();
    for (const item of configs) {
        for (const [hostPort, web] of entries(item.Web, 'Web')) {
            if (!isObject(web)) throw new Error(`serve configuration: Web['${hostPort}'] is not an object`);
            for (const [, handler] of entries(web.Handlers, 'Handlers')) {
                if (targetsPort(handler?.Proxy, port)) served.add(hostPort.toLowerCase());
            }
        }
        for (const [listenPort, handler] of entries(item.TCP, 'TCP')) {
            if (targetsPort(handler?.TCPForward, port)) forwardedPorts.add(String(listenPort));
        }
        for (const [hostPort, allowed] of entries(item.AllowFunnel, 'AllowFunnel')) {
            if (allowed === true) funnel.add(hostPort.toLowerCase());
        }
    }
    const funnelPorts = new Set([...funnel].map((hostPort) => hostPort.slice(hostPort.lastIndexOf(':') + 1)));
    return {
        serving: served.size > 0,
        tcpForward: forwardedPorts.size > 0,
        funnel: [...served].some((hostPort) => funnel.has(hostPort)) || [...forwardedPorts].some((listen) => funnelPorts.has(listen)),
    };
}

// Reads `tailscale status --json --peers=false`.
export function parseSelfStatus(status) {
    if (!isObject(status) || !isObject(status.Self)) throw new Error('tailscale status has no Self entry');
    const addresses = Array.isArray(status.Self.TailscaleIPs) ? status.Self.TailscaleIPs.filter((ip) => typeof ip === 'string' && net.isIP(ip)) : [];
    if (addresses.length === 0) throw new Error('tailscale status lists no address of this machine');
    return {
        running: status.BackendState === 'Running',
        dnsName: typeof status.Self.DNSName === 'string' ? status.Self.DNSName.trim().toLowerCase().replace(/\.$/, '') : '',
        selfAddresses: addresses,
    };
}

// The PID of a running service in `sc.exe queryex <name>`, or null.
export function parseServicePid(text) {
    const value = String(text);
    if (!/^\s*STATE\s*:\s*4\b/m.test(value)) return null;
    const pid = Number(/^\s*PID\s*:\s*(\d+)/m.exec(value)?.[1] ?? 0);
    return pid > 0 ? pid : null;
}

// A read shared only by callers whose mark it postdates: readSince(mark)
// reuses a running read only when it started after `mark()` returned that
// value, so a caller never gets a read that began before its connection.
export function freshReader(read) {
    let started = 0;
    let current = null;
    function readSince(since = started) {
        if (current && current.seq > since) return current.promise;
        const seq = ++started;
        const promise = read().finally(() => { if (current?.promise === promise) current = null; });
        current = { seq, promise };
        return promise;
    }
    readSince.mark = () => started;
    return readSince;
}

// Why the state is unknown, as a fixed code for /api/health and
// `factory console status`: the raw error text, which may carry paths or
// program output, goes to console.log only.
export const STATE_ERRORS = Object.freeze(['tailscale-serve-status', 'tailscale-status', 'service-query', 'service-stopped', 'serve-config', 'self-status']);

async function step(code, action) {
    try {
        return await action();
    } catch (error) {
        throw Object.assign(new Error(`${code}: ${error?.message ?? error}`), { stateError: code });
    }
}

// `run(file, args)` resolves with stdout; `tailscale` is the CLI path.
export function createServeMonitor({ port, run, tailscale = 'tailscale', intervalMs = 60_000, maxAgeMs = 180_000, now = Date.now, log = () => {} }) {
    let state = { ok: false, reason: 'serve-state-unknown', checkedAt: null };
    let timer = null;
    let logged = null;
    // A refresh joins a read that is already running, so reads never overlap.
    const read = freshReader(async () => {
        let result;
        try {
            const [serveText, statusText, serviceText] = await Promise.all([
                step('tailscale-serve-status', () => run(tailscale, ['serve', 'status', '--json'])),
                step('tailscale-status', () => run(tailscale, ['status', '--json', '--peers=false'])),
                step('service-query', () => run('sc', ['queryex', SERVICE_NAME]))]);
            const serve = await step('serve-config', () => analyzeServeConfig(serveText.trim() === '' ? {} : JSON.parse(serveText), port));
            const servicePid = parseServicePid(serviceText);
            if (servicePid === null) throw Object.assign(new Error(`the ${SERVICE_NAME} service is not running`), { stateError: 'service-stopped' });
            const self = await step('self-status', () => parseSelfStatus(JSON.parse(statusText)));
            result = { ok: true, checkedAt: now(), ...serve, ...self, servicePid };
            logged = null;
        } catch (error) {
            if (logged !== error.message) log(`tailscale state unknown: ${error.message}`);
            logged = error.message;
            result = { ok: false, reason: 'serve-state-unknown', error: STATE_ERRORS.includes(error.stateError) ? error.stateError : 'tailscale-state', checkedAt: now() };
        }
        state = result;
        return result;
    });
    const refresh = () => read(0);
    return {
        refresh,
        current() {
            if (state.ok && now() - state.checkedAt > maxAgeMs) return { ...state, ok: false, reason: 'serve-state-unknown' };
            return state;
        },
        start() {
            refresh();
            timer = setInterval(() => refresh(), intervalMs);
            timer.unref?.();
        },
        close() { clearInterval(timer); },
    };
}

// Why proxied requests are refused in this state, or null.
export function serveBlockReason(state, host) {
    if (!state?.ok) return 'serve-state-unknown';
    if (state.funnel) return 'funnel';
    if (state.tcpForward) return 'serve-tcp-forward';
    if (!state.serving) return 'not-served';
    if (!state.running) return 'tailscale-stopped';
    if (state.dnsName !== host) return 'tailnet-host';
    return null;
}
