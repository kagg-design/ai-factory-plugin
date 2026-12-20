// The only ways the console reads factory data:
//   - `factory status --json --all` (docs/status-json.md)
//   - Read-FactoryEvents and Get-FactoryReplayedTaskStatuses, through the
//     read bridge scripts/console-bridge.ps1 (docs/dev/FACTORY-EVENT-LOG.md),
//     and the metrics computed from the same read in a second bridge
//     (docs/dev/FACTORY-METRICS.md)
//   - `factory status` to reconcile, then `factory sessions` (docs/dev/SESSION-INDEX.md)
// Every child gets an environment without the worker, orchestrator and actor
// variables, so the factory CLI acts for the operator who opened the console.

import { spawn } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import { isTaskId } from './contracts.js';

const INHERITED_ROLE_VARIABLES = ['CLAUDE_FACTORY_TASK_ID', 'CLAUDE_FACTORY_ORCHESTRATOR', 'CLAUDE_FACTORY_EVENT_ACTOR', 'CLAUDE_FACTORY_CONSOLE_TOKEN'];

export function childEnvironment(env = process.env) {
    const copy = { ...env };
    for (const name of Object.keys(copy)) {
        if (INHERITED_ROLE_VARIABLES.includes(name.toUpperCase())) delete copy[name];
    }
    return copy;
}

export function runProcess(command, args, { cwd = os.homedir(), timeoutMs = 120_000, killOnTimeout = true, env = childEnvironment() } = {}) {
    return new Promise((resolve, reject) => {
        const child = spawn(command, args, { cwd, env, windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] });
        const stdout = [];
        const stderr = [];
        let settled = false;
        const finish = (callback) => { if (!settled) { settled = true; clearTimeout(timer); callback(); } };
        const timer = setTimeout(() => finish(() => {
            if (killOnTimeout) child.kill();
            reject(new Error(`${path.basename(command)} ${args.slice(-4).join(' ')} did not finish within ${Math.round(timeoutMs / 1000)} s.`));
        }), timeoutMs);
        child.stdout.on('data', (chunk) => stdout.push(chunk));
        child.stderr.on('data', (chunk) => stderr.push(chunk));
        child.on('error', (error) => finish(() => reject(error)));
        child.on('close', (code) => finish(() => resolve({ code, stdout: Buffer.concat(stdout).toString('utf8'), stderr: Buffer.concat(stderr).toString('utf8') })));
    });
}

// `-Name:value` is one argument: pwsh -File binds the whole value to Name even
// when it starts with '-', so no value can become a parameter of its own.
export function namedArgument(name, value) {
    if (typeof value !== 'string' || value === '' || /[\0\r\n]/.test(value)) throw new Error(`Refusing ${name} ${JSON.stringify(value)}.`);
    if (name === 'Repository' && !path.win32.isAbsolute(value) && !path.posix.isAbsolute(value)) throw new Error(`Refusing a relative repository path ${JSON.stringify(value)}.`);
    return `-${name}:${value}`;
}

function parseJsonOutput(result, what) {
    if (result.code !== 0) {
        const detail = result.stderr.trim().split(/\r?\n/).slice(-3).join(' ') || `exit code ${result.code}`;
        throw new Error(`${what} failed: ${detail}`);
    }
    try {
        return JSON.parse(result.stdout);
    } catch {
        throw new Error(`${what} returned output that is not JSON.`);
    }
}

export class ReadBridge {
    constructor({ pwsh, script, timeoutMs = 60_000, log = () => {} }) {
        Object.assign(this, { pwsh, script, timeoutMs, log });
        this.child = null;
        this.next = 0;
        this.pending = new Map();
    }

    start() {
        const child = spawn(this.pwsh, ['-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', this.script],
            { cwd: os.homedir(), env: childEnvironment(), windowsHide: true, stdio: ['pipe', 'pipe', 'pipe'] });
        this.child = child;
        readline.createInterface({ input: child.stdout }).on('line', (line) => {
            let message;
            try { message = JSON.parse(line); } catch { return this.log(`bridge wrote a line that is not JSON: ${line.slice(0, 200)}`); }
            const waiter = this.pending.get(message.id);
            if (!waiter) return;
            this.pending.delete(message.id);
            clearTimeout(waiter.timer);
            if (message.ok) waiter.resolve(message.result);
            else waiter.reject(new Error(message.error || 'The read bridge reported an error.'));
        });
        readline.createInterface({ input: child.stderr }).on('line', (line) => this.log(`bridge: ${line}`));
        child.on('error', (error) => this.fail(child, error));
        child.on('exit', (code) => this.fail(child, new Error(`The read bridge exited with code ${code}.`)));
    }

    fail(child, error) {
        if (this.child !== child) return;
        this.child = null;
        for (const waiter of this.pending.values()) { clearTimeout(waiter.timer); waiter.reject(error); }
        this.pending.clear();
    }

    request(op, payload = {}, { timeoutMs = this.timeoutMs } = {}) {
        if (!this.child) this.start();
        const id = ++this.next;
        return new Promise((resolve, reject) => {
            const timer = setTimeout(() => {
                this.pending.delete(id);
                reject(new Error(`The read bridge did not answer '${op}' within ${Math.round(timeoutMs / 1000)} s.`));
                this.stop();
            }, timeoutMs);
            this.pending.set(id, { resolve, reject, timer });
            this.child.stdin.write(`${JSON.stringify({ id, op, ...payload })}\n`);
        });
    }

    stop() {
        const child = this.child;
        if (!child) return;
        this.fail(child, new Error('The read bridge was stopped.'));
        child.stdin.end();
        child.kill();
    }
}

export function createCliSources({ pluginRoot, pwsh = 'pwsh', log = () => {}, run = runProcess, bridge = null, metricsBridge = null }) {
    const entry = path.join(pluginRoot, 'factory.ps1');
    const factory = (args, options) => run(pwsh, ['-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', entry, ...args], options);
    const script = path.join(pluginRoot, 'scripts', 'console-bridge.ps1');
    const reader = bridge ?? new ReadBridge({ pwsh, script, log });
    // A bridge answers one request at a time. Metrics read every factory's
    // whole log, so they run in a bridge of their own: probes and event reads
    // (the live updates) go on meanwhile, and their timeouts never stop a
    // metrics read. That bridge keeps each factory's read while its log is unchanged.
    const metricsReader = metricsBridge ?? new ReadBridge({ pwsh, script, timeoutMs: 180_000, log });
    return {
        async readStatus() {
            return parseJsonOutput(await factory(['status', '--json', '--all'], { timeoutMs: 120_000 }), 'factory status --json --all');
        },
        async reconcile({ repositoryPath }) {
            // Killed on timeout, so a hung reconciliation never piles up behind the next one.
            const result = await factory(['status', namedArgument('Repository', repositoryPath)], { cwd: repositoryPath, timeoutMs: 120_000 });
            if (result.code !== 0) throw new Error(`factory status failed: ${result.stderr.trim().split(/\r?\n/).pop() || `exit code ${result.code}`}`);
        },
        async readConversation({ repositoryPath, taskId, offset, limit }) {
            if (!isTaskId(taskId)) throw new Error(`Refusing task ID ${JSON.stringify(taskId)}.`);
            const page = [['--limit', limit], ['--offset', offset]].flatMap(([name, value]) => {
                if (!Number.isInteger(value) || value < 0 || value > 2_147_483_647) throw new Error(`Refusing ${name} ${JSON.stringify(value)}.`);
                return [name, String(value)];
            });
            const args = ['sessions', namedArgument('Target', taskId), ...page, namedArgument('Repository', repositoryPath)];
            return parseJsonOutput(await factory(args, { cwd: repositoryPath, timeoutMs: 120_000 }), 'factory sessions');
        },
        readEvents({ projectData, taskId = '' }) {
            return reader.request('events', { projectData, taskId });
        },
        probe({ projects, homes }) {
            return reader.request('probe', { projects, homes });
        },
        readMetrics({ projects, weeks, now }) {
            return metricsReader.request('metrics', { projects, weeks, now });
        },
        close() { reader.stop(); metricsReader.stop(); },
    };
}
