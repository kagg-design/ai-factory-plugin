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

test('probes and event reads go on while a slow metrics read runs', { timeout: 60_000 }, async () => {
    // A stand-in bridge that takes 6 s for metrics and answers anything else at once.
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'console-slow-bridge-'));
    fs.mkdirSync(path.join(root, 'scripts'));
    fs.writeFileSync(path.join(root, 'scripts', 'console-bridge.ps1'), [
        'while ($null -ne ($line = [Console]::In.ReadLine())) {',
        '    $request = $line | ConvertFrom-Json',
        "    if ($request.op -eq 'metrics') { Start-Sleep -Seconds 6 }",
        '    [Console]::Out.WriteLine((@{ id = $request.id; ok = $true; result = @{ op = $request.op; pid = $PID } } | ConvertTo-Json -Compress))',
        '    [Console]::Out.Flush()',
        '}',
    ].join('\n'));
    const sources = createCliSources({ pluginRoot: root });
    try {
        let metricsDone = false;
        const metrics = sources.readMetrics({ projects: [], weeks: 26, now: '2026-12-18T00:00:00.000Z' }).then((result) => { metricsDone = true; return result; });
        const probe = await sources.probe({ projects: [], homes: [] });
        const events = await sources.readEvents({ projectData: 'C:\\FactoryRuntime\\projects\\example-0a1b2c3d' });
        assert.equal(metricsDone, false, 'the probe and the events read did not wait for metrics');
        assert.deepEqual([probe.op, events.op], ['probe', 'events']);
        const report = await metrics;
        assert.equal(report.op, 'metrics');
        assert.notEqual(report.pid, probe.pid, 'metrics run in a bridge of their own');
    } finally {
        sources.close();
        fs.rmSync(root, { recursive: true, force: true });
    }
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
        // The same read through the metrics contract: every gap is listed next to the week it touches.
        const metrics = await sources.readMetrics({ weeks: 2, now: '2026-12-18T00:00:00.000Z', projects: [
            { projectId: 'demo-01020304', name: 'demo', projectData, ledgerStatuses: { 'T-1': 'running' } },
            { projectId: 'broken-0badf00d', name: 'broken', error: { kind: 'factory-unreadable', message: 'state.json is missing.' } },
            { projectId: 'escape-01020304', name: 'escape', projectData: home },
        ] });
        assert.equal(metrics.timeZone, 'UTC');
        assert.equal(metrics.baseline.groups[0].tickets, 71);
        const [demo, broken, escape] = metrics.factories;
        assert.deepEqual(demo.gaps.map((gap) => gap.kind), ['incomplete-read', 'partial-line', 'missing-seq', 'missing-seq', 'replay-mismatch']);
        assert.equal(demo.gaps[4].taskId, 'T-2', 'T-2 replays queued but the ledger does not list it');
        assert.deepEqual(demo.weeks.map((week) => week.gaps.length), [2, 5]);
        assert.equal(demo.weeks[1].measures.tasksDone, 0);
        assert.equal(demo.weeks[1].measures.escapedDefects.status, 'not-recorded');
        assert.equal(broken.gaps[0].kind, 'unreadable-factory');
        assert.equal(broken.weeks[1].measures, null);
        assert.match(escape.error.message, /projectData must be/);
        assert.equal(metrics.total.factories, 3);
        // The metrics bridge keeps a factory's read while its log is unchanged, and reads a changed log again.
        const request = { weeks: 2, now: '2026-12-18T00:00:00.000Z', projects: [{ projectId: 'demo-01020304', name: 'demo', projectData, ledgerStatuses: { 'T-1': 'running' } }] };
        assert.deepEqual((await sources.readMetrics(request)).factories[0], demo, 'an unchanged log gives the same report');
        fs.writeFileSync(path.join(events, 'factory-events.ndjson'), `${line(6, 'T-2', 'task.queued', 'queued')}\n${line(8, 'T-1', 'task.running', 'running')}\n${line(9, 'T-1', 'task.held', 'held')}\n`);
        const changed = (await sources.readMetrics(request)).factories[0];
        assert.equal(changed.read.events, 4);
        assert.deepEqual(changed.gaps.map((gap) => gap.kind), ['incomplete-read', 'missing-seq', 'missing-seq', 'replay-mismatch', 'replay-mismatch']);
        await assert.rejects(sources.readMetrics({ weeks: 27, now: '2026-12-18T00:00:00.000Z', projects: [] }), /weeks must be from 1 to 26/);
    } finally {
        sources.close();
        fs.rmSync(home, { recursive: true, force: true });
    }
});
