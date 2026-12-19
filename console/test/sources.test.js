import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { findSequenceGaps } from '../server/contracts.js';
import { childEnvironment, createCliSources } from '../server/sources.js';
import { event } from './fixtures.js';

const PLUGIN_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');

test('children never inherit the worker, orchestrator, actor or token variables', () => {
    const env = childEnvironment({ PATH: 'p', CLAUDE_FACTORY_TASK_ID: 't', claude_factory_orchestrator: 'o', CLAUDE_FACTORY_EVENT_ACTOR: 'worker', CLAUDE_FACTORY_CONSOLE_TOKEN: 's', CLAUDE_FACTORY_HOME: 'h' });
    assert.deepEqual(env, { PATH: 'p', CLAUDE_FACTORY_HOME: 'h' });
});

test('the CLI sources call factory.ps1 with the documented read commands', async () => {
    const runs = [];
    const run = async (command, args, options) => {
        runs.push({ command, args: args.slice(args.indexOf('-File') + 1), options });
        return { code: 0, stdout: args.includes('sessions') ? '{"taskId":"T-1"}' : '{"schemaVersion":1,"projects":[]}', stderr: '' };
    };
    const sources = createCliSources({ pluginRoot: 'C:\\plugin', pwsh: 'pwsh.exe', run, bridge: { request: async () => ({}), stop() {} } });
    await sources.readStatus();
    await sources.reconcile({ repositoryPath: 'C:\\src\\example' });
    await sources.readConversation({ repositoryPath: 'C:\\src\\example', taskId: 'T-1', offset: 100, limit: 50 });
    assert.deepEqual(runs.map((item) => item.args), [
        ['C:\\plugin\\factory.ps1', 'status', '--json', '--all'],
        ['C:\\plugin\\factory.ps1', 'status', '-Repository:C:\\src\\example'],
        ['C:\\plugin\\factory.ps1', 'sessions', '-Target:T-1', '--limit', '50', '--offset', '100', '-Repository:C:\\src\\example'],
    ]);
    assert.notEqual(runs[1].options.killOnTimeout, false, 'a hung reconciliation is killed on timeout');
    runs.length = 0;
    for (const taskId of ['-Command:help', '-Command', '--limit', 'T 1', 'T:1', '', 'T-1\n-Force']) {
        await assert.rejects(sources.readConversation({ repositoryPath: 'C:\\src\\example', taskId, offset: 0, limit: 1 }), /Refusing task ID/, JSON.stringify(taskId));
    }
    await assert.rejects(sources.readConversation({ repositoryPath: 'C:\\src\\example', taskId: 'T-1', offset: 2 ** 31, limit: 1 }), /Refusing --offset/);
    await assert.rejects(sources.readConversation({ repositoryPath: '-Command:help', taskId: 'T-1', offset: 0, limit: 1 }), /relative repository path/);
    await assert.rejects(sources.reconcile({ repositoryPath: 'relative\\repo' }), /relative repository path/);
    assert.equal(runs.length, 0, 'no child process starts for a refused argument');
    const failing = createCliSources({ pluginRoot: 'C:\\plugin', run: async () => ({ code: 1, stdout: '', stderr: 'factory: boom' }), bridge: { request: async () => ({}), stop() {} } });
    await assert.rejects(failing.readStatus(), /factory status --json --all failed: factory: boom/);
});

test('the read bridge returns Read-FactoryEvents results, incomplete reads and probes', { timeout: 60_000 }, async () => {
    const home = fs.mkdtempSync(path.join(os.tmpdir(), 'console-bridge-'));
    const projectData = path.join(home, 'projects', 'demo-01020304');
    const events = path.join(projectData, 'events');
    fs.mkdirSync(events, { recursive: true });
    const line = (seq, taskId, type, toStatus) => JSON.stringify(event(seq, taskId, type, { toStatus, eventId: `id-${seq}` }));
    // Segment 1 is missing, so the read is incomplete; the last line is a partial write.
    fs.writeFileSync(path.join(events, 'factory-events.000002.ndjson'), `${line(5, 'T-1', 'task.queued', 'queued')}\n`);
    fs.writeFileSync(path.join(events, 'factory-events.ndjson'), `${line(6, 'T-2', 'task.queued', 'queued')}\n${line(8, 'T-1', 'task.running', 'running')}\n{"seq":9,"eventI`);
    fs.writeFileSync(path.join(projectData, 'state.json'), '{}');
    const sources = createCliSources({ pluginRoot: PLUGIN_ROOT });
    try {
        const all = await sources.readEvents({ projectData });
        assert.equal(all.complete, false);
        assert.deepEqual(all.events.map((item) => item.seq), [5, 6, 8]);
        assert.deepEqual(all.replayedStatuses, { 'T-1': 'running', 'T-2': 'queued' });
        assert.deepEqual(findSequenceGaps(all.events).map((gap) => [gap.afterSeq, gap.beforeSeq]), [[0, 5], [6, 8]]);
        const task = await sources.readEvents({ projectData, taskId: 'T-1' });
        assert.deepEqual(task.events.map((item) => item.seq), [5, 8]);
        const probe = await sources.probe({ projects: [{ projectId: 'demo-01020304', projectData }], homes: [home] });
        assert.match(probe.projects['demo-01020304'].state, /^\d+:2$/);
        assert.match(probe.projects['demo-01020304'].events, /^factory-events\.000002\.ndjson=\d+:\d+\|factory-events\.ndjson=\d+:\d+$/);
        assert.equal(probe.homes[home], 'demo-01020304');
        await assert.rejects(sources.readEvents({ projectData: home }), /projectData must be/);
    } finally {
        sources.close();
        fs.rmSync(home, { recursive: true, force: true });
    }
});
