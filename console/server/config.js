// Console configuration. The bind address is fixed: the console listens on the
// IPv4 loopback address only and refuses any other host.

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

export const CONSOLE_HOST = '127.0.0.1';
export const DEFAULT_PORT = 47800;
export const STATUS_FLOOR_MS = 60_000;
export const STATUS_CHANGE_MIN_MS = 20_000;
export const PROBE_INTERVAL_MS = 2_000;

const here = path.dirname(fileURLToPath(import.meta.url));
export const CONSOLE_ROOT = path.resolve(here, '..');
export const PLUGIN_ROOT = path.resolve(CONSOLE_ROOT, '..');
export const STATIC_DIR = path.join(CONSOLE_ROOT, 'dist');

export function assertLoopbackHost(host) {
    if (host !== CONSOLE_HOST) {
        throw new Error(`The console binds ${CONSOLE_HOST} only; refusing host '${host}'.`);
    }
    return host;
}

export function parsePort(value, source = 'port') {
    const text = String(value ?? '').trim();
    if (!/^\d{1,5}$/.test(text)) {
        throw new Error(`${source} must be an integer from 1024 to 65535.`);
    }
    const port = Number(text);
    if (port < 1024 || port > 65535) {
        throw new Error(`${source} must be an integer from 1024 to 65535.`);
    }
    return port;
}

function parseInterval(value, fallback, source) {
    if (value === undefined || value === '') return fallback;
    const number = Number(value);
    if (!Number.isInteger(number) || number < 250) throw new Error(`${source} must be an integer of at least 250 ms.`);
    return number;
}

// Phone access (docs/dev/CONSOLE-PHONE.md) is configured in tailscale.json,
// which `factory console tailscale set` writes next to console.json:
// { schemaVersion: 1, ownerLogin, host, pathSecret }. The owner login is set
// explicitly, never learned from a request; it is compared exactly after
// trimming. The host is this machine's <machine>.<tailnet>.ts.net name.
const OWNER_LOGIN = /^[^\s@]{1,128}@[^\s@]{1,128}$/;
const TAILNET_HOST = /^(?=.{1,253}$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\.ts\.net$/;
const PATH_SECRET = /^[0-9a-f]{64}$/;

export function parseOwnerLogin(value) {
    const text = typeof value === 'string' ? value.trim() : '';
    if (!OWNER_LOGIN.test(text)) throw new Error("The owner login must be one Tailscale login such as 'name@example.test' or 'name@github'.");
    return text;
}

export function parseTailnetHost(value) {
    const text = typeof value === 'string' ? value.trim().toLowerCase().replace(/\.$/, '') : '';
    if (!TAILNET_HOST.test(text)) throw new Error("The host must be this machine's name on the tailnet, '<machine>.<tailnet>.ts.net'.");
    return text;
}

// The validated phone access configuration, null when the file is absent;
// an unreadable or invalid file is an error.
export function loadTailscaleConfig(file, read = (name) => fs.readFileSync(name, 'utf8')) {
    if (!file) return null;
    let text;
    try {
        text = read(file);
    } catch (error) {
        if (error?.code === 'ENOENT') return null;
        throw new Error(`tailscale.json cannot be read: ${error.message}`);
    }
    let document;
    try { document = JSON.parse(text.replace(/^\uFEFF/, '')); } catch { throw new Error('tailscale.json is not JSON.'); }
    if (document?.schemaVersion !== 1) throw new Error('tailscale.json has an unknown schemaVersion.');
    if (typeof document.pathSecret !== 'string' || !PATH_SECRET.test(document.pathSecret)) throw new Error('tailscale.json has no valid pathSecret; run factory console tailscale rotate.');
    return Object.freeze({ ownerLogin: parseOwnerLogin(document.ownerLogin), host: parseTailnetHost(document.host), pathSecret: document.pathSecret });
}

// Reads `--port N`, `--log-file PATH`, `--plugin-root PATH` and
// `--tailscale-file PATH` from argv. The shutdown token and instance ID arrive
// through the environment, so they never appear in a process listing; the
// path secret stays in tailscale.json for the same reason.
export function resolveConfig(argv = process.argv.slice(2), env = process.env) {
    const options = {};
    for (let index = 0; index < argv.length; index++) {
        const name = argv[index];
        if (!['--port', '--log-file', '--plugin-root', '--host', '--tailscale-file'].includes(name) || index + 1 >= argv.length) {
            throw new Error(`Unknown or incomplete console option '${name}'.`);
        }
        options[name.slice(2)] = argv[++index];
    }
    const host = assertLoopbackHost(options.host ?? CONSOLE_HOST);
    const portText = options.port ?? env.CLAUDE_FACTORY_CONSOLE_PORT;
    return {
        host,
        port: portText === undefined || portText === '' ? DEFAULT_PORT : parsePort(portText),
        pluginRoot: path.resolve(options['plugin-root'] ?? PLUGIN_ROOT),
        logFile: options['log-file'] ? path.resolve(options['log-file']) : null,
        tailscaleFile: options['tailscale-file'] ? path.resolve(options['tailscale-file']) : null,
        token: env.CLAUDE_FACTORY_CONSOLE_TOKEN || '',
        instanceId: env.CLAUDE_FACTORY_CONSOLE_INSTANCE || `c${process.pid}x${Date.now().toString(36)}`,
        pwsh: env.CLAUDE_FACTORY_CONSOLE_PWSH || 'pwsh',
        statusFloorMs: parseInterval(env.CLAUDE_FACTORY_CONSOLE_STATUS_FLOOR_MS, STATUS_FLOOR_MS, 'CLAUDE_FACTORY_CONSOLE_STATUS_FLOOR_MS'),
        statusChangeMinMs: parseInterval(env.CLAUDE_FACTORY_CONSOLE_STATUS_MIN_MS, STATUS_CHANGE_MIN_MS, 'CLAUDE_FACTORY_CONSOLE_STATUS_MIN_MS'),
        probeIntervalMs: parseInterval(env.CLAUDE_FACTORY_CONSOLE_PROBE_MS, PROBE_INTERVAL_MS, 'CLAUDE_FACTORY_CONSOLE_PROBE_MS'),
    };
}
