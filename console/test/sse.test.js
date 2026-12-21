import assert from 'node:assert/strict';
import http from 'node:http';
import path from 'node:path';
import test from 'node:test';
import { PROBE_INTERVAL_MS, STATUS_CHANGE_MIN_MS } from '../server/config.js';
import { SseHub } from '../server/sse.js';
import { event, fakeSources, startConsole } from './helpers.js';

const EXAMPLE_DATA = path.join('C:\\FactoryRuntime', 'projects', 'example-0a1b2c3d');
// Reads server-sent events until `count` named messages arrived.
function readStream(port, { lastEventId, count = 1, timeoutMs = 5000 } = {}) {
    return new Promise((resolve, reject) => {
        const messages = [];
        const headers = lastEventId ? { 'Last-Event-ID': lastEventId } : {};
        const request = http.get({ host: '127.0.0.1', port, path: '/api/stream', headers }, (response) => {
            let buffer = '';
            response.setEncoding('utf8');
            response.on('end', () => { clearTimeout(timer); resolve(messages); });
            response.on('data', (chunk) => {
                buffer += chunk;
                let end;
                while ((end = buffer.indexOf('\n\n')) >= 0) {
                    const block = buffer.slice(0, end);
                    buffer = buffer.slice(end + 2);
                    const message = { id: null, type: 'message', data: null };
                    for (const line of block.split('\n')) {
                        if (line.startsWith('id: ')) message.id = line.slice(4);
                        else if (line.startsWith('event: ')) message.type = line.slice(7);
                        else if (line.startsWith('data: ')) message.data = JSON.parse(line.slice(6));
                    }
                    if (message.data === null) continue;
                    messages.push(message);
                    if (messages.filter((item) => item.type !== 'hello').length >= count) { clearTimeout(timer); request.destroy(); resolve(messages); }
                }
            });
        });
        const timer = setTimeout(() => { request.destroy(); reject(new Error(`Only ${messages.length} stream messages arrived: ${JSON.stringify(messages.map((m) => m.type))}`)); }, timeoutMs);
        request.on('error', (error) => { if (error.code !== 'ECONNRESET') reject(error); });
    });
}

const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function until(condition, timeoutMs = 3000) {
    const deadline = Date.now() + timeoutMs;
    while (!condition()) {
        if (Date.now() > deadline) throw new Error('Condition not reached in time.');
        await wait(20);
    }
}

test('status changes and new events reach a subscriber without a reload', async () => {
    const events = { [EXAMPLE_DATA]: { complete: true, passes: 1, events: [event(1, 'T-42', 'task.queued', { toStatus: 'queued' })] } };
    const sources = fakeSources({ events, probe: { projects: { 'example-0a1b2c3d': { state: 's1', events: 'e1' } }, homes: { 'C:\\FactoryRuntime': 'a' } } });
    const consoleApp = await startConsole({ sources, readModelOptions: { statusFloorMs: 60_000 } });
    try {
        const first = readStream(consoleApp.port, { count: 4 });
        const initial = await first;
        const status = initial.find((message) => message.type === 'status');
        assert.equal(status.data.document.projects[0].state, 'running');
        const baseline = initial.find((message) => message.type === 'events' && message.data.baseline);
        assert.ok(baseline, 'the first read of a log is a baseline');
        assert.equal(baseline.data.lastEvent.seq, 1, 'a baseline still names the newest event');

        const next = readStream(consoleApp.port, { lastEventId: initial.at(-1).id, count: 2 });
        await wait(100);
        sources.state.status.projects[0].tasks[1].stateText = 'worker finished';
        events[EXAMPLE_DATA].events.push(event(2, 'T-42', 'task.running', { toStatus: 'running' }));
        sources.state.probe = { projects: { 'example-0a1b2c3d': { state: 's2', events: 'e2' } }, homes: { 'C:\\FactoryRuntime': 'a' } };
        const pushed = await next;
        const statusPush = pushed.find((message) => message.type === 'status');
        assert.equal(statusPush.data.document.projects[0].tasks[1].stateText, 'worker finished');
        const eventPush = pushed.find((message) => message.type === 'events');
        assert.deepEqual(eventPush.data.events.map((item) => item.seq), [2]);
        assert.equal(eventPush.data.readState.lastSeq, 2);
        assert.equal(eventPush.data.lastEvent.seq, 2);
        assert.ok(pushed.every((message) => message.type === 'hello' || /^run1-\d+$/.test(message.id)));
    } finally {
        await consoleApp.close();
    }
});

// The wait for the event is bounded by the throttle window itself, not by wall
// time: under parallel load a probe tick can come late, but it must still beat
// the throttled status read.
test('a new task event reaches a subscriber within the status throttle window', { timeout: STATUS_CHANGE_MIN_MS + 15_000 }, async () => {
    const events = { [EXAMPLE_DATA]: { complete: true, passes: 1, events: [event(1, 'T-42', 'task.queued', { toStatus: 'queued' })] } };
    const probe = (n) => ({ projects: { 'example-0a1b2c3d': { state: `s${n}`, events: `e${n}` } }, homes: { 'C:\\FactoryRuntime': 'a' } });
    const sources = fakeSources({ events, probe: probe(1) });
    // The shipped intervals: a probe every 2 s, a change-driven status read at most every 20 s.
    const consoleApp = await startConsole({ sources, readModelOptions: { probeIntervalMs: PROBE_INTERVAL_MS, statusChangeMinMs: STATUS_CHANGE_MIN_MS, statusFloorMs: 60_000 } });
    // A page that stays open keeps polling on its timer; a new connection would start an immediate tick.
    let open = null;
    try {
        open = readStream(consoleApp.port, { count: 99, timeoutMs: 2 * STATUS_CHANGE_MIN_MS }).catch(() => null);
        // The open page's first tick may publish before this connection is made:
        // replaying from the start of the run gets those messages either way.
        const initial = await readStream(consoleApp.port, { lastEventId: 'run1-0', count: 4 });
        await wait(300);
        const statusReads = sources.calls.filter(([name]) => name === 'status').length;
        const next = readStream(consoleApp.port, { lastEventId: initial.at(-1).id, count: 1, timeoutMs: STATUS_CHANGE_MIN_MS });
        const written = Date.now();
        events[EXAMPLE_DATA].events.push(event(2, 'T-44', 'task.queued', { toStatus: 'queued' }));
        sources.state.probe = probe(2);
        const pushed = (await next).find((message) => message.type === 'events');
        const elapsed = Date.now() - written;
        assert.deepEqual(pushed.data.events.map((item) => item.taskId), ['T-44']);
        assert.ok(elapsed < STATUS_CHANGE_MIN_MS, `the event arrived after ${elapsed} ms`);
        assert.equal(sources.calls.filter(([name]) => name === 'status').length, statusReads, 'the status throttle still holds the status read back');
    } finally {
        await consoleApp.close();
        await open;
    }
});

test('an unchanged state file does not rerun the status command', async () => {
    const sources = fakeSources({ probe: { projects: { 'example-0a1b2c3d': { state: 's1', events: 'e1' } }, homes: {} } });
    const consoleApp = await startConsole({ sources, readModelOptions: { statusFloorMs: 60_000 } });
    try {
        await readStream(consoleApp.port, { count: 1 });
        const stream = readStream(consoleApp.port, { count: 99, timeoutMs: 600 }).catch(() => null);
        await until(() => sources.calls.filter(([name]) => name === 'probe').length >= 6);
        await stream;
        assert.ok(sources.calls.filter(([name]) => name === 'status').length <= 2, 'status only runs on a change or the floor interval');
    } finally {
        await consoleApp.close();
    }
});

test('a reconnect with Last-Event-ID replays exactly what was missed', async () => {
    const consoleApp = await startConsole({ sources: fakeSources({ status: new Error('quiet') }) });
    try {
        consoleApp.readModel.setActive = () => {};
        const ids = ['a', 'b', 'c'].map((name) => consoleApp.hub.publish('test', { name }));
        const replay = await readStream(consoleApp.port, { lastEventId: ids[0], count: 2 });
        assert.deepEqual(replay.filter((message) => message.type === 'test').map((message) => [message.id, message.data.name]),
            [[ids[1], 'b'], [ids[2], 'c']]);
        const hello = replay.find((message) => message.type === 'hello');
        assert.equal(hello.data.lastId, ids[2]);
    } finally {
        await consoleApp.close();
    }
});

test('an ID from another console run or older than the buffer asks for a resync', async () => {
    const hub = new SseHub({ instanceId: 'run1', bufferSize: 2 });
    for (let index = 0; index < 5; index++) hub.publish('test', { index });
    assert.equal(hub.missedSince('run0-3'), null, 'another instance');
    assert.equal(hub.missedSince('run1-1'), null, 'older than the buffer');
    assert.equal(hub.missedSince('run1-9'), null, 'from the future');
    assert.equal(hub.missedSince('garbage'), null);
    assert.deepEqual(hub.missedSince('run1-3').map((message) => message.id), ['run1-4', 'run1-5']);
    assert.deepEqual(hub.missedSince('run1-5'), []);

    const consoleApp = await startConsole({ sources: fakeSources({ status: new Error('quiet') }) });
    try {
        consoleApp.readModel.setActive = () => {};
        const messages = await readStream(consoleApp.port, { lastEventId: 'previous-run-12', count: 1 });
        assert.equal(messages.find((message) => message.type !== 'hello').type, 'resync');
    } finally {
        await consoleApp.close();
    }
});

test('polling stops when the last subscriber leaves', async () => {
    const consoleApp = await startConsole();
    try {
        await readStream(consoleApp.port, { count: 1 });
        await until(() => consoleApp.hub.clients.size === 0);
        assert.equal(consoleApp.readModel.active, false);
        const probes = consoleApp.sources.calls.filter(([name]) => name === 'probe').length;
        await wait(200);
        assert.equal(consoleApp.sources.calls.filter(([name]) => name === 'probe').length, probes);
    } finally {
        await consoleApp.close();
    }
});
