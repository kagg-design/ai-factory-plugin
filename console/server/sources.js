// The only ways the console reads factory data:
//   - `factory status --json --all` (docs/status-json.md)
//   - Read-FactoryEvents and Get-FactoryReplayedTaskStatuses, through the
//     read bridge scripts/console-bridge.ps1 (docs/dev/FACTORY-EVENT-LOG.md),
//     and the metrics computed from the same read in a second bridge
//     (docs/dev/FACTORY-METRICS.md)
//   - `factory status` to reconcile, then `factory sessions` (docs/dev/SESSION-INDEX.md)
//   - `factory question list --json` (docs/dev/FACTORY-QUESTION-RECORDS.md)
//   - `factory inspect TASK_ID -NoReconcile` for a GO or MY CALL plan and risks
//   - scripts/console-launch.ps1 for session status, terminal start and chat wake
// and the existing queue and record commands:
//   - `factory question answer RECORD_ID --qN yes|no|other:TEXT [--note TEXT]`
//   - `factory go TASK_ID` and `factory reject TASK_ID -Keep [REASON]`
//   - `factory purge record PROJECT_ID -ExpectedFolder FOLDER... [-AllCopies] [-Force] [-IncludePluginRuntime] -Yes --json`
//     for an old factory record, with one -ExpectedFolder per confirmed folder
// Every child gets an environment without the worker, orchestrator and actor
// variables, so the factory CLI acts for the operator who opened the console.

import { spawn } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import { CHOICES, DECISIONS, isRecordId } from './answers.js';
import { isProjectId, isTaskId } from './contracts.js';
import { isLaunchAction } from './launchers.js';

const INHERITED_ROLE_VARIABLES = ['CLAUDE_FACTORY_TASK_ID', 'CLAUDE_FACTORY_ORCHESTRATOR', 'CLAUDE_FACTORY_EVENT_ACTOR', 'CLAUDE_FACTORY_CONSOLE_TOKEN'];

export function childEnvironment(env = process.env) {
    const copy = { ...env };
    for (const name of Object.keys(copy)) {
        if (INHERITED_ROLE_VARIABLES.includes(name.toUpperCase())) delete copy[name];
    }
    return copy;
}

// settleOnExitMs: resolve that long after the process exits even when a child
// it started detached still holds its output pipes open.
// A timeout rejects with kind 'timeout'; without killOnTimeout the process
// keeps running and the error's `exited` promise resolves when it ends.
export function runProcess(command, args, { cwd = os.homedir(), timeoutMs = 120_000, killOnTimeout = true, settleOnExitMs = null, env = childEnvironment() } = {}) {
    return new Promise((resolve, reject) => {
        const child = spawn(command, args, { cwd, env, windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] });
        const exited = new Promise((resolveExit) => { child.once('exit', () => resolveExit()); child.once('error', () => resolveExit()); });
        const stdout = [];
        const stderr = [];
        let settled = false;
        const finish = (callback) => { if (!settled) { settled = true; clearTimeout(timer); callback(); } };
        const timer = setTimeout(() => finish(() => {
            if (killOnTimeout) child.kill();
            const error = new Error(`${path.basename(command)} ${args.slice(-4).join(' ')} did not finish within ${Math.round(timeoutMs / 1000)} s.`);
            reject(Object.assign(error, { kind: 'timeout', exited: killOnTimeout ? null : exited }));
        }), timeoutMs);
        child.stdout.on('data', (chunk) => stdout.push(chunk));
        child.stderr.on('data', (chunk) => stderr.push(chunk));
        const done = (code) => finish(() => resolve({ code, stdout: Buffer.concat(stdout).toString('utf8'), stderr: Buffer.concat(stderr).toString('utf8') }));
        child.on('error', (error) => finish(() => reject(error)));
        child.on('close', done);
        if (settleOnExitMs !== null) child.on('exit', (code) => setTimeout(() => done(code), settleOnExitMs).unref?.());
    });
}

// `-Name:value` is one argument: pwsh -File binds the whole value to Name even
// when it starts with '-', so no value can become a parameter of its own.
export function namedArgument(name, value) {
    if (typeof value !== 'string' || value === '' || /[\0\r\n]/.test(value)) throw new Error(`Refusing ${name} ${JSON.stringify(value)}.`);
    if (name === 'Repository' && !path.win32.isAbsolute(value) && !path.posix.isAbsolute(value)) throw new Error(`Refusing a relative repository path ${JSON.stringify(value)}.`);
    return `-${name}:${value}`;
}

// Free text for a write can start with a dash, and pwsh -File binds such an
// argument as a parameter name (also with an en or em dash: '-Repository:X'
// or '\u2013ClaudeCommand:X'). A leading space keeps it a value; the factory
// CLI trims it.
export function textArgument(value) {
    if (typeof value !== 'string' || !value.trim() || /[\0\r\n]/.test(value)) throw new Error(`Refusing text ${JSON.stringify(value)}.`);
    return ` ${value}`;
}

// A write command's failure keeps the CLI's own last lines for the operator.
export class CliError extends Error {
    constructor(what, result) {
        const detail = result.stderr.trim().split(/\r?\n/).slice(-3).join(' ') || `exit code ${result.code}`;
        super(`${what} failed: ${detail}`);
        this.kind = 'cli';
        this.exitCode = result.code;
    }
}

function parseJsonOutput(result, what) {
    if (result.code !== 0) throw new CliError(what, result);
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

const WRITE_OPTIONS = (cwd) => ({ cwd, timeoutMs: 300_000, killOnTimeout: false, settleOnExitMs: 1_000 });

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
        async launch(action, id) {
            const args = ['-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
                path.join(pluginRoot, 'scripts', 'console-launch.ps1'), '-Action', action];
            if (action !== 'list') {
                if (!isLaunchAction(action) || !isProjectId(id)) throw new Error('Invalid launcher request.');
                args.push(namedArgument('ProjectId', id));
            }
            return parseJsonOutput(await run(pwsh, args, { timeoutMs: 120_000, killOnTimeout: action === 'list', settleOnExitMs: 150 }), 'console launcher');
        },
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
        async readQuestions({ repositoryPath, all = false }) {
            const args = ['question', 'list', '--json', ...(all ? ['--all'] : []), namedArgument('Repository', repositoryPath)];
            return parseJsonOutput(await factory(args, { cwd: repositoryPath, timeoutMs: 60_000 }), 'factory question list --json');
        },
        // Saved state only: -NoReconcile, so the read starts no session reconciliation.
        async readTaskDetails({ repositoryPath, taskId }) {
            if (!isTaskId(taskId)) throw new Error(`Refusing task ID ${JSON.stringify(taskId)}.`);
            const result = await factory(['inspect', namedArgument('Target', taskId), '-NoReconcile', namedArgument('Repository', repositoryPath)], { cwd: repositoryPath, timeoutMs: 60_000 });
            if (result.code !== 0) throw new CliError('factory inspect', result);
            return result.stdout;
        },
        // A write is never killed half way: it may already have reached the worker.
        async answerQuestion({ repositoryPath, recordId, answers, note = '' }) {
            if (!isRecordId(recordId)) throw new Error(`Refusing record ID ${JSON.stringify(recordId)}.`);
            const tokens = answers.flatMap(({ number, choice, text }) => {
                if (!Number.isInteger(number) || number < 1 || number > 99 || !CHOICES.includes(choice)) throw new Error(`Refusing answer ${JSON.stringify({ number, choice })}.`);
                return [`--q${number}`, choice === 'other' ? `other:${textArgument(text)}` : choice];
            });
            if (!tokens.length) throw new Error('Refusing an answer without questions.');
            const args = ['question', 'answer', recordId, ...tokens, ...(note ? ['--note', textArgument(note)] : []), namedArgument('Repository', repositoryPath)];
            return parseJsonOutput(await factory(args, WRITE_OPTIONS(repositoryPath)), 'factory question answer');
        },
        async decideTask({ repositoryPath, taskId, decision, reason = '' }) {
            if (!isTaskId(taskId)) throw new Error(`Refusing task ID ${JSON.stringify(taskId)}.`);
            if (!DECISIONS.includes(decision)) throw new Error(`Refusing decision ${JSON.stringify(decision)}.`);
            const args = decision === 'go'
                ? ['go', namedArgument('Target', taskId), namedArgument('Repository', repositoryPath)]
                : ['reject', namedArgument('Target', taskId), '-Keep', ...(reason ? [textArgument(reason)] : []), namedArgument('Repository', repositoryPath)];
            const result = await factory(args, WRITE_OPTIONS(repositoryPath));
            if (result.code !== 0) throw new CliError(`factory ${decision}`, result);
            return { output: result.stdout.trim().split(/\r?\n/).slice(-40).join('\n') };
        },
        // An old record has no repository: the command runs from the home folder.
        // -ExpectedFolder makes the command refuse unless the record is still in the confirmed folder.
        async removeRecord({ projectId, folders = [], allCopies = false, force = false, includePluginRuntime = false }) {
            if (!isProjectId(projectId)) throw new Error(`Refusing project ID ${JSON.stringify(projectId)}.`);
            if (!Array.isArray(folders) || !folders.length) throw new Error('Refusing a removal without a confirmed folder.');
            for (const folder of folders) {
                if (typeof folder !== 'string' || !path.isAbsolute(folder) || /[\r\n]/.test(folder)) throw new Error(`Refusing folder ${JSON.stringify(folder)}.`);
            }
            const args = ['purge', 'record', projectId, ...folders.flatMap((folder) => ['-ExpectedFolder', folder]), ...(allCopies ? ['-AllCopies'] : []), ...(force ? ['-Force'] : []),
                ...(includePluginRuntime ? ['-IncludePluginRuntime'] : []), '-Yes', '--json'];
            return parseJsonOutput(await factory(args, WRITE_OPTIONS(os.homedir())), 'factory purge record');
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
