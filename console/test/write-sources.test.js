import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { createCliSources, runProcess, textArgument } from '../server/sources.js';

const REPO = 'C:\\src\\example';

function recordingSources(stdout = '{"recordId":"qr-0123456789abcdef","status":"answered"}', code = 0, stderr = '') {
    const runs = [];
    const run = async (command, args, options) => {
        runs.push({ command, args: args.slice(args.indexOf('-File') + 2), options });
        return { code, stdout, stderr };
    };
    return { runs, sources: createCliSources({ pluginRoot: 'C:\\plugin', pwsh: 'pwsh.exe', run, bridge: { request: async () => ({}), stop() {} } }) };
}

test('the answer runs factory question answer with one argument per token and no shell', async () => {
    const { runs, sources } = recordingSources();
    const result = await sources.answerQuestion({ repositoryPath: REPO, recordId: 'qr-0123456789abcdef', note: '-Repository:C:\\evil & calc', answers: [
        { number: 1, choice: 'yes', text: '' }, { number: 2, choice: 'other', text: '"300" | seconds; -Yes' }, { number: 3, choice: 'no', text: '' }] });
    assert.equal(result.status, 'answered');
    assert.deepEqual(runs[0].args, ['question', 'answer', 'qr-0123456789abcdef', '--q1', 'yes', '--q2', 'other: "300" | seconds; -Yes', '--q3', 'no',
        '--note', ' -Repository:C:\\evil & calc', '-Repository:C:\\src\\example']);
    assert.equal(runs[0].command, 'pwsh.exe');
    assert.equal(runs[0].options.cwd, REPO);
    assert.equal(runs[0].options.killOnTimeout, false, 'a write is never killed half way');
    assert.ok(runs[0].options.settleOnExitMs > 0, 'a detached child cannot hold the request open');
});

test('the answer refuses arguments the factory CLI could read as options', async () => {
    const { runs, sources } = recordingSources();
    const answers = [{ number: 1, choice: 'yes', text: '' }];
    await assert.rejects(sources.answerQuestion({ repositoryPath: REPO, recordId: '-Command:help', answers }), /Refusing record ID/);
    await assert.rejects(sources.answerQuestion({ repositoryPath: REPO, recordId: 'qr-0123456789abcdef', answers: [{ number: 0, choice: 'yes' }] }), /Refusing answer/);
    await assert.rejects(sources.answerQuestion({ repositoryPath: REPO, recordId: 'qr-0123456789abcdef', answers: [{ number: 1, choice: '-Force' }] }), /Refusing answer/);
    await assert.rejects(sources.answerQuestion({ repositoryPath: REPO, recordId: 'qr-0123456789abcdef', answers: [{ number: 1, choice: 'other', text: 'a\nb' }] }), /Refusing text/);
    await assert.rejects(sources.answerQuestion({ repositoryPath: REPO, recordId: 'qr-0123456789abcdef', answers: [] }), /without questions/);
    await assert.rejects(sources.answerQuestion({ repositoryPath: '-Command:x', recordId: 'qr-0123456789abcdef', answers }), /relative repository path/);
    assert.equal(runs.length, 0);
    assert.equal(textArgument('\u2013Yes'), ' \u2013Yes', 'an en dash is also kept a value');
});

test('a failed answer reports the CLI error lines', async () => {
    const { sources } = recordingSources('', 1, 'line 1\nStale answer refused: The worker of task T-1 is not blocked.\n');
    await assert.rejects(sources.answerQuestion({ repositoryPath: REPO, recordId: 'qr-0123456789abcdef', answers: [{ number: 1, choice: 'yes' }] }),
        (error) => error.kind === 'cli' && error.exitCode === 1 && /factory question answer failed: .*Stale answer refused/.test(error.message));
});

test('GO and reject run the existing factory go and factory reject -Keep commands', async () => {
    const { runs, sources } = recordingSources('Approved\nCommit: abc\n');
    assert.deepEqual(await sources.decideTask({ repositoryPath: REPO, taskId: 'T-42', decision: 'go' }), { output: 'Approved\nCommit: abc' });
    await sources.decideTask({ repositoryPath: REPO, taskId: 'T-42', decision: 'reject', reason: '-Yes' });
    await sources.decideTask({ repositoryPath: REPO, taskId: 'T-42', decision: 'reject' });
    assert.deepEqual(runs.map((item) => item.args), [
        ['go', '-Target:T-42', '-Repository:C:\\src\\example'],
        ['reject', '-Target:T-42', '-Keep', ' -Yes', '-Repository:C:\\src\\example'],
        ['reject', '-Target:T-42', '-Keep', '-Repository:C:\\src\\example'],
    ]);
    await assert.rejects(sources.decideTask({ repositoryPath: REPO, taskId: '-Force', decision: 'go' }), /Refusing task ID/);
    await assert.rejects(sources.decideTask({ repositoryPath: REPO, taskId: 'T-42', decision: 'merge' }), /Refusing decision/);
});

test('questions and task details are read per factory with its repository', async () => {
    const { runs, sources } = recordingSources('{"schemaVersion":1,"projectId":"example-0a1b2c3d","records":[]}');
    assert.equal((await sources.readQuestions({ repositoryPath: REPO })).projectId, 'example-0a1b2c3d');
    await sources.readQuestions({ repositoryPath: REPO, all: true });
    await sources.readTaskDetails({ repositoryPath: REPO, taskId: 'T-42' });
    assert.deepEqual(runs.map((item) => item.args), [
        ['question', 'list', '--json', '-Repository:C:\\src\\example'],
        ['question', 'list', '--json', '--all', '-Repository:C:\\src\\example'],
        ['inspect', '-Target:T-42', '-NoReconcile', '-Repository:C:\\src\\example'],
    ]);
    await assert.rejects(sources.readTaskDetails({ repositoryPath: REPO, taskId: '-Yes' }), /Refusing task ID/);
});

test('a mocked CLI receives shell metacharacters verbatim: no shell runs', async () => {
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'console-cli-'));
    const script = path.join(directory, 'echo-argv.js');
    fs.writeFileSync(script, 'process.stdout.write(JSON.stringify(process.argv.slice(2)));\n');
    try {
        const args = ['other: "a" & echo pwned | more', '%PATH%', '$(whoami)', ' -Yes', '`id`'];
        const result = await runProcess(process.execPath, [script, ...args], { cwd: directory });
        assert.equal(result.code, 0);
        assert.deepEqual(JSON.parse(result.stdout), args);
    } finally {
        fs.rmSync(directory, { recursive: true, force: true });
    }
});

test('a write that outlives its timeout keeps running and reports when it exits', { timeout: 20_000 }, async () => {
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'console-cli-'));
    const marker = path.join(directory, 'finished');
    const script = path.join(directory, 'slow.js');
    fs.writeFileSync(script, `setTimeout(() => require('node:fs').writeFileSync(${JSON.stringify(marker)}, 'yes'), 1500);\n`);
    try {
        // Not inside the directory: Windows refuses to remove a running process's working directory.
        const error = await runProcess(process.execPath, [script], { cwd: os.tmpdir(), timeoutMs: 200, killOnTimeout: false }).then(() => null, (failure) => failure);
        assert.equal(error?.kind, 'timeout');
        assert.ok(error.exited instanceof Promise);
        assert.equal(fs.existsSync(marker), false, 'it was still running at the timeout');
        await error.exited;
        assert.equal(fs.readFileSync(marker, 'utf8'), 'yes', 'it was not killed');
        const killed = await runProcess(process.execPath, [script], { cwd: os.tmpdir(), timeoutMs: 200 }).then(() => null, (failure) => failure);
        assert.equal(killed.kind, 'timeout');
        assert.equal(killed.exited, null, 'a read is killed on its timeout');
    } finally {
        fs.rmSync(directory, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 });
    }
});

test('a write settles after its process exits even if a detached child keeps the pipes', async () => {
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'console-cli-'));
    const script = path.join(directory, 'detach.js');
    // The grandchild inherits stdout and outlives its parent by 8 s.
    fs.writeFileSync(script, "const { spawn } = require('node:child_process'); spawn(process.execPath, ['-e', 'setTimeout(() => {}, 8000)'], { stdio: 'inherit' }).unref(); process.stdout.write('done');\n");
    try {
        const started = Date.now();
        const result = await runProcess(process.execPath, [script], { cwd: directory, timeoutMs: 6_000, settleOnExitMs: 200 });
        assert.equal(result.stdout, 'done');
        assert.ok(Date.now() - started < 5_000, 'it did not wait for the grandchild');
    } finally {
        fs.rmSync(directory, { recursive: true, force: true });
    }
});
