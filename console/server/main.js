// Entry point: `node console/server/main.js [--port N] [--log-file PATH]`.
// `factory console start` runs it detached; see docs/dev/CONSOLE.md.

import fs from 'node:fs';
import path from 'node:path';
import { createConsoleApp } from './app.js';
import { resolveConfig, STATIC_DIR } from './config.js';
import { ReadModel } from './read-model.js';
import { createCliSources } from './sources.js';
import { SseHub } from './sse.js';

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

async function main() {
    const config = resolveConfig();
    const log = createLog(config.logFile);
    const sources = createCliSources({ pluginRoot: config.pluginRoot, pwsh: config.pwsh, log });
    const readModel = new ReadModel({ sources, statusFloorMs: config.statusFloorMs, statusChangeMinMs: config.statusChangeMinMs, probeIntervalMs: config.probeIntervalMs, log });
    const hub = new SseHub({ instanceId: config.instanceId, onClientsChanged: (count) => readModel.setActive(count > 0) });
    readModel.on('status', (snapshot) => hub.publish('status', snapshot));
    readModel.on('events', (change) => hub.publish('events', change));

    let stopping = false;
    async function stop(reason) {
        if (stopping) return;
        stopping = true;
        log(`console stopping (${reason})`);
        await readModel.close();
        sources.close();
        await app.close();
        process.exit(0);
    }

    const app = createConsoleApp({
        port: config.port, readModel, hub, staticDir: STATIC_DIR, token: config.token,
        instanceId: config.instanceId, version: readVersion(config.pluginRoot), log,
        onShutdown: () => setImmediate(() => stop('shutdown request')),
    });
    await app.listen();
    log(`console listening on http://127.0.0.1:${config.port}/ (pid ${process.pid}, instance ${config.instanceId})`);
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
