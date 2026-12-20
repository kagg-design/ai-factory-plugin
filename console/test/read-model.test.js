import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { resolveConfig, STATUS_CHANGE_MIN_MS } from '../server/config.js';
import { ReadModel } from '../server/read-model.js';
import { runProcess } from '../server/sources.js';
import { fakeSources } from './helpers.js';

const probeWith = (state) => ({ projects: { 'example-0a1b2c3d': { state, events: 'e1' } }, homes: {} });

test('a changed state file triggers a status read no sooner than the minimum interval', async () => {
    let clock = 0;
    const sources = fakeSources({ probe: probeWith('s0') });
    const model = new ReadModel({ sources, statusFloorMs: 60_000, statusChangeMinMs: 20_000, now: () => clock });
    const reads = () => sources.calls.filter(([name]) => name === 'status').length;
    const tickAt = async (time, state) => { clock = time; if (state) sources.state.probe = probeWith(state); await model.tick(); return reads(); };

    assert.equal(await tickAt(0), 1, 'the first tick reads the status');
    assert.equal(await tickAt(2_000, 's1'), 1, 'a change right after a read waits');
    assert.equal(await tickAt(4_000, 's2'), 1);
    assert.equal(await tickAt(19_999), 1);
    assert.equal(await tickAt(20_000), 2, 'the waiting change is read once the interval passed, with no new change');
    assert.equal(await tickAt(22_000), 2, 'no change, no read');
    assert.equal(await tickAt(39_000), 2);
    assert.equal(await tickAt(41_000, 's3'), 3, 'a change after the interval is read at once');
    assert.equal(await tickAt(100_000), 3);
    assert.equal(await tickAt(101_000), 4, 'the floor still reads an unchanged machine');
    assert.equal(STATUS_CHANGE_MIN_MS, 20_000);
    assert.equal(resolveConfig([], {}).statusChangeMinMs, 20_000);
    assert.equal(resolveConfig([], { CLAUDE_FACTORY_CONSOLE_STATUS_MIN_MS: '45000' }).statusChangeMinMs, 45_000);
    assert.throws(() => resolveConfig([], { CLAUDE_FACTORY_CONSOLE_STATUS_MIN_MS: '10' }), /at least 250 ms/);
});

test('new events are read while a slow status read is still running', async () => {
    const sources = fakeSources({ probe: probeWith('s0') });
    const model = new ReadModel({ sources, statusFloorMs: 60_000, statusChangeMinMs: 0, now: () => 0 });
    await model.tick();
    const readStatus = sources.readStatus;
    let finish;
    sources.readStatus = async () => { await new Promise((resolve) => { finish = resolve; }); return readStatus(); };
    sources.state.probe = { projects: { 'example-0a1b2c3d': { state: 's1', events: 'e2' } }, homes: {} };
    const eventReads = () => sources.calls.filter(([name, , taskId]) => name === 'events' && taskId === '').length;
    const before = eventReads();
    const tick = model.tick();
    await new Promise((resolve) => setTimeout(resolve, 20));
    assert.equal(eventReads(), before + 1, 'the changed log was read before the status read finished');
    assert.ok(finish, 'the status read is in flight');
    finish();
    await tick;
});

test('a status read that fails during the event reads is not an unhandled rejection', async () => {
    const sources = fakeSources({ probe: probeWith('s0') });
    const model = new ReadModel({ sources, statusFloorMs: 60_000, statusChangeMinMs: 0, now: () => 0 });
    await model.tick();
    const readEvents = sources.readEvents;
    sources.readEvents = async (options) => { await new Promise((resolve) => setTimeout(resolve, 30)); return readEvents(options); };
    sources.state.probe = { projects: { 'example-0a1b2c3d': { state: 's1', events: 'e2' } }, homes: {} };
    sources.state.status = { schemaVersion: 1, generatedAt: '2026-12-17T15:30:00Z', machine: {}, projects: [] };
    model.on('status', () => { throw new Error('listener failed'); });
    const unhandled = [];
    const onUnhandled = (reason) => unhandled.push(reason);
    process.on('unhandledRejection', onUnhandled);
    try {
        await assert.rejects(model.tick(), /listener failed/, 'the failure still reaches the tick');
        await new Promise((resolve) => setTimeout(resolve, 10));
    } finally {
        process.off('unhandledRejection', onUnhandled);
    }
    assert.deepEqual(unhandled, []);
});

test('concurrent conversation reads share one reconciliation', async () => {
    const sources = fakeSources();
    let finish;
    sources.reconcile = async ({ repositoryPath }) => {
        sources.calls.push(['reconcile', repositoryPath]);
        await new Promise((resolve) => { finish = resolve; });
    };
    let clock = 0;
    const model = new ReadModel({ sources, reconcileThrottleMs: 15_000, now: () => clock });
    const reads = [1, 2, 3].map(() => model.getConversation('example-0a1b2c3d', 'T-42'));
    await new Promise((resolve) => setTimeout(resolve, 20));
    clock = 30_000;
    const late = model.getConversation('example-0a1b2c3d', 'T-43');
    await new Promise((resolve) => setTimeout(resolve, 20));
    assert.equal(sources.calls.filter(([name]) => name === 'reconcile').length, 1, 'one reconciliation runs while it is in flight');
    finish();
    const results = await Promise.all([...reads, late]);
    assert.ok(results.every((result) => result.reconcile.ran && result.conversation), 'every reader waited for it');
    assert.equal(sources.calls.filter(([name]) => name === 'sessions').length, 4);
    clock = 40_000;
    assert.equal((await model.getConversation('example-0a1b2c3d', 'T-42')).reconcile.ran, false, 'the throttle counts from its end');
    clock = 45_001;
    sources.reconcile = async () => { sources.calls.push(['reconcile']); throw new Error('timed out'); };
    const failed = await model.getConversation('example-0a1b2c3d', 'T-42');
    assert.equal(failed.reconcile.error.kind, 'reconcile');
    assert.equal(sources.calls.filter(([name]) => name === 'reconcile').length, 2);
});

test('a child that outlives its timeout is killed', { timeout: 20_000 }, async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'console-kill-'));
    const pidFile = path.join(dir, 'pid');
    try {
        const script = `require('fs').writeFileSync(${JSON.stringify(pidFile)}, String(process.pid)); setInterval(() => {}, 1000);`;
        await assert.rejects(runProcess(process.execPath, ['-e', script], { timeoutMs: 1_500 }), /did not finish within/);
        const pid = Number(fs.readFileSync(pidFile, 'utf8'));
        const alive = () => { try { process.kill(pid, 0); return true; } catch { return false; } };
        const deadline = Date.now() + 5_000;
        while (alive() && Date.now() < deadline) await new Promise((resolve) => setTimeout(resolve, 50));
        assert.equal(alive(), false, 'the timed-out child no longer runs');
    } finally {
        fs.rmSync(dir, { recursive: true, force: true });
    }
});
