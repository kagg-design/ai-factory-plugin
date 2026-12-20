// Proof that a TCP connection to the console was opened by tailscaled
// (docs/dev/CONSOLE-PHONE.md). The path secret alone is not enough on
// Windows: tailscaled gives every Windows user it lets connect read and write
// access to its local API, so another account on this machine can read the
// serve configuration and the secret in it. That account cannot open a
// connection as the "Tailscale" service process (LocalSystem) without
// administrator rights, so the owner of the client end of the connection is
// compared with the PID of that service.
//
// Both are read in the same lookup, `netstat -ano -p TCP` together with
// `sc.exe queryex Tailscale`, which starts only after the connection was
// accepted. A PID names one live process at a time, so a PID left over from a
// tailscaled that has since restarted cannot pass: the service PID is never
// older than the connection table it is compared with.
//
// Cost: at most one lookup (two short child processes) per new connection,
// and only after every cheaper check of its first request passed; later
// requests on a kept-alive connection reuse a successful result. Only one
// lookup runs at a time for the whole console: connections that arrive while
// one runs wait for the next, which they all share. An owner or a service
// PID that cannot be read, or an owner that is not unique, refuses the
// connection.

import { execFile } from 'node:child_process';
import fs from 'node:fs';
import { parseServicePid, SERVICE_NAME } from './tailscale-state.js';

const RUN_TIMEOUT_MS = 10_000;

// The PID that owns the client end of 127.0.0.1:<clientPort> -> 127.0.0.1:<consolePort>
// in `netstat -ano -p TCP`, or null unless exactly one is listed.
export function parseNetstatOwner(text, clientPort, consolePort) {
    const owners = new Set();
    for (const line of String(text).split(/\r?\n/)) {
        const fields = line.trim().split(/\s+/);
        if (fields[0] !== 'TCP' || fields.length < 4) continue;
        if (fields[1] === `127.0.0.1:${clientPort}` && fields[2] === `127.0.0.1:${consolePort}` && /^\d+$/.test(fields.at(-1))) owners.add(Number(fields.at(-1)));
    }
    return owners.size === 1 ? [...owners][0] : null;
}

// A read that never overlaps itself. readSince(mark) resolves with a read
// that started after `mark()` returned that value: the running one when it
// did, else the next one, which starts when the running one settles and is
// shared by everyone waiting for it.
export function serialReader(read) {
    let started = 0;
    let running = null;
    let queued = null;
    function start() {
        const seq = ++started;
        const promise = read();
        running = { seq, promise };
        promise.then(() => {}, () => {}).then(() => { if (running?.promise === promise) running = null; });
        return promise;
    }
    function readSince(since = started) {
        if (running && running.seq > since) return running.promise;
        if (!running) return start();
        queued ??= running.promise.then(() => {}, () => {}).then(() => { queued = null; return start(); });
        return queued;
    }
    readSince.mark = () => started;
    return readSince;
}

// proof(socket) resolves with null when tailscaled opened the connection,
// else with the refusal reason. proof.track(socket) runs for each accepted
// connection and costs nothing: it records which lookups postdate it.
export function createConnectionProof({ port, monitor, run, platform = process.platform, refreshAfterMismatchMs = 15_000, now = Date.now }) {
    const accepted = new WeakMap();
    const cache = new WeakMap();
    const lookup = serialReader(async () => {
        const [table, service] = await Promise.all([run('netstat', ['-ano', '-p', 'TCP']), run('sc', ['queryex', SERVICE_NAME])]);
        return { table, servicePid: parseServicePid(service) };
    });
    let lastKick = -Infinity;
    async function prove(socket) {
        if (platform !== 'win32') return 'proxy-proof-unsupported';
        const since = accepted.get(socket) ?? lookup.mark();
        let owner;
        let servicePid;
        try {
            const read = await lookup(since);
            owner = parseNetstatOwner(read.table, socket.remotePort, port);
            servicePid = read.servicePid;
        } catch {
            return 'proxy-process';
        }
        const state = monitor.current();
        if (!state.ok) return 'serve-state-unknown';
        // tailscaled restarted since the monitor read the state: read it
        // again soon, at most once per interval.
        if (servicePid !== state.servicePid && now() - lastKick >= refreshAfterMismatchMs) { lastKick = now(); monitor.refresh(); }
        return owner !== null && servicePid !== null && owner === servicePid ? null : 'proxy-process';
    }
    // Only a success stays cached: a refusal is forgotten once it settles, so
    // a later request on the same connection is looked up again (the console
    // also closes the connection after an identity refusal, see app.js).
    function proof(socket) {
        if (!socket) return Promise.resolve('proxy-process');
        if (!cache.has(socket)) {
            const pending = prove(socket).catch(() => 'proxy-process').then((reason) => {
                if (reason !== null && cache.get(socket) === pending) cache.delete(socket);
                return reason;
            });
            cache.set(socket, pending);
        }
        return cache.get(socket);
    }
    proof.track = (socket) => { accepted.set(socket, lookup.mark()); };
    return proof;
}

export function defaultTailscaleExe(env = process.env) {
    if (env.CLAUDE_FACTORY_TAILSCALE) return env.CLAUDE_FACTORY_TAILSCALE;
    const installed = 'C:\\Program Files\\Tailscale\\tailscale.exe';
    return process.platform === 'win32' && fs.existsSync(installed) ? installed : 'tailscale';
}

// Runs a program without a shell or a window, with a time limit; the Windows
// tools by their absolute path, so a file in the working directory or on PATH
// cannot stand in for them.
export function runProgram(file, args) {
    const system = `${process.env.SystemRoot || 'C:\\Windows'}\\System32\\`;
    const resolved = file === 'netstat' || file === 'sc' ? `${system}${file}.exe` : file;
    return new Promise((resolve, reject) => {
        execFile(resolved, args, { timeout: RUN_TIMEOUT_MS, windowsHide: true, maxBuffer: 8 * 1024 * 1024 }, (error, stdout) => (error ? reject(error) : resolve(String(stdout))));
    });
}
