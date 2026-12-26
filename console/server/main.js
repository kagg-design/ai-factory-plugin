// Entry point: `node console/server/main.js [--port N] [--log-file PATH]`.
// `factory console start` runs it detached; see docs/dev/CONSOLE.md.

import fs from 'node:fs';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { createConsoleApp } from './app.js';
import { loadTailscaleConfig, resolveConfig, STATIC_DIR } from './config.js';
import { directLoopbackResolver } from './identity.js';
import { ReadModel } from './read-model.js';
import { childEnvironment, createCliSources } from './sources.js';
import { createLaunchers } from './launchers.js';
import { SseHub } from './sse.js';
import { createPhoneAccess } from './tailscale.js';

const LOG_LIMIT = 1024 * 1024;

function createLog(file) {
    return (message) => {
        const line = `${new Date().toISOString()} ${message}\n`;
        if (!file) return process.stderr.write(line);
        try {
            if (fs.existsSync(file) && fs.statSync(file).size > LOG_LIMIT) fs.renameSync(file, `${file}.1`);
            fs.appendFileSync(file, line);
        } catch {
            process.stderr.write(line);
        }
    };
}

function readVersion(pluginRoot) {
    try {
        return JSON.parse(fs.readFileSync(path.join(pluginRoot, 'MANIFEST.json'), 'utf8')).version ?? null;
    } catch {
        return null;
    }
}

function startTray(config, favorites, log) {
    if (process.platform !== 'win32' || process.env.CLAUDE_FACTORY_CONSOLE_NO_TRAY === '1') return;
    const tray = spawn(config.pwsh, ['-NoProfile', '-NoLogo', '-NonInteractive', '-STA', '-ExecutionPolicy', 'Bypass',
        '-File', path.join(config.pluginRoot, 'scripts', 'console-tray.ps1'), '-Port', String(config.port), '-ParentId', String(process.pid)],
    { windowsHide: true, env: childEnvironment(), stdio: ['ignore', 'pipe', 'ignore'] });
    tray.on('error', () => log('could not start the Windows tray icon'));
    tray.on('exit', (code) => { if (code) log('Windows tray icon stopped with exit code ' + code); });
    createInterface({ input: tray.stdout }).on('line', (line) => { if (line === 'favorites') favorites(false); });
}

async function main() {
    const config = resolveConfig();
    const logon = process.env.CLAUDE_FACTORY_CONSOLE_LOGON === '1';
    delete process.env.CLAUDE_FACTORY_CONSOLE_LOGON;
    const log = createLog(config.logFile);
    const sources = createCliSources({ pluginRoot: config.pluginRoot, pwsh: config.pwsh, log });
    const readModel = new ReadModel({ sources, statusFloorMs: config.statusFloorMs, statusChangeMinMs: config.statusChangeMinMs, probeIntervalMs: config.probeIntervalMs, log });
    const hub = new SseHub({ instanceId: config.instanceId, onClientsChanged: (count) => readModel.setActive(count > 0) });
    readModel.on('status', (snapshot) => hub.publish('status', snapshot));
    readModel.on('events', (change) => hub.publish('events', change));
    readModel.on('questions', (change) => hub.publish('questions', change));

    // Phone access: an invalid tailscale.json leaves it off, reported in /api/health.
    let phone = null;
    let phoneState = () => ({ configured: false });
    try {
        const tailscale = loadTailscaleConfig(config.tailscaleFile);
        if (tailscale) {
            phone = createPhoneAccess({ config: tailscale, port: config.port, log });
            phoneState = phone.state;
        }
    } catch (error) {
        log(`phone access is off: ${error.message}`);
        phoneState = () => ({ configured: true, blocked: 'configuration', error: 'tailscale-json' });
    }

    let stopping = false;
    async function stop(reason) {
        if (stopping) return;
        stopping = true;
        log(`console stopping (${reason})`);
        phone?.close();
        await readModel.close();
        sources.close();
        await app.close();
        process.exit(0);
    }

    const launchers = config.logFile && config.token ? createLaunchers({ directory: path.dirname(config.logFile), sources, readModel, log }) : null;
    const app = createConsoleApp({
        launchers,
        port: config.port, readModel, hub, staticDir: STATIC_DIR, token: config.token,
        instanceId: config.instanceId, version: readVersion(config.pluginRoot), log,
        identityResolvers: phone ? [phone.resolver, directLoopbackResolver] : undefined,
        onConnection: phone?.onConnection, tailscaleState: phoneState,
        // The owner may write from the phone, as from the laptop, only from a page paired with factory console pair --phone.
        phone: phone ? { ownerLogin: phoneState().ownerLogin, host: phoneState().host } : null,
        onShutdown: () => setImmediate(() => stop('shutdown request')),
    });
    await app.listen();
    if (launchers) {
        let batch;
        const favorites = (automaticOnly) => {
            batch ??= launchers.startFavorites(automaticOnly).catch(() => log('could not read favorites at startup')).finally(() => { batch = null; });
        };
        startTray(config, favorites, log);
        if (logon) favorites(true);
    }
    log(`console listening on http://127.0.0.1:${config.port}/ (pid ${process.pid}, instance ${config.instanceId})`);
    if (phone) {
        phone.start();
        log(`phone access configured for ${phoneState().ownerLogin} at https://${phoneState().host}/`);
    }
    for (const signal of ['SIGINT', 'SIGTERM', 'SIGBREAK']) process.on(signal, () => stop(signal));
}

// `factory console start` gives the service no stdio, so failures go to the log file too.
function fail(error) {
    const message = error?.code === 'EADDRINUSE' ? `Port is already in use: ${error.message}` : `console failed: ${error?.stack ?? error}`;
    let logFile = null;
    try { logFile = resolveConfig().logFile; } catch { /* the configuration itself failed */ }
    createLog(logFile)(message);
    process.exit(1);
}

process.on('uncaughtException', fail);
main().catch(fail);
