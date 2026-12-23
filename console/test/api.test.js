import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { event, fakeSources, fixture, getJson, rawRequest, startConsole } from './helpers.js';

const EXAMPLE_DATA = path.join('C:\\FactoryRuntime', 'projects', 'example-0a1b2c3d');

async function withConsole(options, body) {
    const consoleApp = await startConsole(options);
    try { await body(consoleApp); } finally { await consoleApp.close(); }
}

test('all factories come from factory status --json schema v1', () => withConsole({}, async ({ url, sources }) => {
    const { status, body } = await getJson(url('/api/factories'));
    assert.equal(status, 200);
    assert.equal(body.error, null);
    assert.equal(body.document.schemaVersion, 1);
    // The document is passed on whole, old records included: the interface hides them.
    assert.deepEqual(body.document.projects.map((project) => project.projectId), ['example-0a1b2c3d', 'quiet-11223344', 'old-55667788', 'broken-0badf00d']);
    assert.equal(body.document.projects[3].error.message, 'state.json is missing.');
    await getJson(url('/api/factories'));
    assert.equal(sources.calls.filter(([name]) => name === 'status').length, 1, 'a fresh status is served from memory');
}));

test('the overview carries the newest event of each factory log already read, without reading one', async () => {
    const events = { [EXAMPLE_DATA]: { complete: true, passes: 1, events: [
        event(1, 'T-42', 'task.queued', { toStatus: 'queued' }), event(2, 'T-43', 'task.running', { toStatus: 'running' }),
    ] } };
    const sources = fakeSources({ events });
    await withConsole({ sources }, async ({ url }) => {
        assert.deepEqual((await getJson(url('/api/factories'))).body.lastEvents, {}, 'no log was read yet');
        assert.equal(sources.calls.filter(([name]) => name === 'events').length, 0, 'the overview reads no event log');
        await getJson(url('/api/factories/example-0a1b2c3d'));
        const { body } = await getJson(url('/api/factories'));
        assert.deepEqual(Object.keys(body.lastEvents), ['example-0a1b2c3d']);
        assert.equal(body.lastEvents['example-0a1b2c3d'].seq, 2);
        assert.equal(body.lastEvents['example-0a1b2c3d'].taskId, 'T-43');
    });
});

test('an old factory record is not watched, asked or read, and its direct link says what it is', async () => {
    const OLD_DATA = path.join('C:\\FactoryRuntime', 'projects', 'old-55667788');
    const events = { [OLD_DATA]: { complete: true, passes: 1, events: [event(1, 'T-90', 'task.queued', { toStatus: 'queued' })] } };
    const sources = fakeSources({ events });
    await withConsole({ sources }, async ({ url, readModel }) => {
        const inbox = await getJson(url('/api/inbox'));
        assert.equal(inbox.status, 200);
        assert.equal(inbox.body.groups.some((group) => group.projectId === 'old-55667788'), false, 'its GO task is not in the inbox');
        assert.equal(inbox.body.problems.some((problem) => problem.projectId === 'old-55667788'), false, 'nor is it an inbox problem');
        assert.equal(sources.calls.some(([name, repository]) => name === 'questions' && repository === 'C:\\src\\old'), false, 'its questions are not read');
        await readModel.tick();
        const [probe] = sources.calls.filter(([name]) => name === 'probe').map(([, args]) => args);
        assert.equal(probe.projects.some((target) => target.projectId === 'old-55667788'), false, 'its files are not probed');
        const { status, body } = await getJson(url('/api/factories/old-55667788'));
        assert.equal(status, 200);
        assert.equal(body.orphaned, true);
        assert.equal(body.project.orphanReason, 'repository-missing');
        assert.equal(body.events, null);
        assert.equal(sources.calls.some(([name, projectData]) => name === 'events' && projectData === OLD_DATA), false, 'its log is not read');
        assert.equal(Object.hasOwn((await getJson(url('/api/factories'))).body.lastEvents, 'old-55667788'), false);
    });
});

test('every task route of an old factory record refuses without reading, reconciling or inspecting it', async () => {
    const sources = fakeSources();
    sources.state.questions['C:\\src\\old'] = { schemaVersion: 1, projectId: 'old-55667788', records: [] };
    await withConsole({ sources }, async ({ url }) => {
        await getJson(url('/api/factories'));
        const before = sources.calls.length;
        for (const route of [
            '/api/factories/old-55667788/tasks/T-90/events',
            '/api/factories/old-55667788/tasks/T-90/conversation',
            '/api/factories/old-55667788/tasks/T-90/conversation?tail=1',
            '/api/factories/old-55667788/tasks/T-90/decision',
            '/api/factories/old-55667788/tasks/T-90/details',
            '/api/factories/old-55667788/questions/qr-1f0c9a2b3c4d5e6f/anchor',
            '/api/factories/old-55667788/search?q=export',
            '/api/factories/old-55667788/search?q=export&taskId=T-90',
            '/api/factories/old-55667788/metrics',
        ]) {
            const { status, body } = await getJson(url(route));
            assert.equal(status, 404, route);
            assert.equal(body.error.kind, 'orphaned', route);
            assert.match(body.error.message, /'old-55667788' is an old factory record without a repository/, route);
        }
        assert.deepEqual(sources.calls.slice(before), [], 'nothing of the old record is read');
        // The same routes of a live factory still read it.
        assert.equal((await getJson(url('/api/factories/example-0a1b2c3d/tasks/T-42/events'))).status, 200);
    });
});

test('an unknown status schema version is a visible error and its data is not used', async () => {
    const status = { ...fixture('status-v1.json'), schemaVersion: 2 };
    await withConsole({ sources: fakeSources({ status }) }, async ({ url }) => {
        const { body } = await getJson(url('/api/factories'));
        assert.equal(body.error.kind, 'status-schema');
        assert.match(body.error.message, /Unknown status schema version 2/);
        assert.equal(body.document, null);
        assert.equal((await getJson(url('/api/factories/example-0a1b2c3d'))).status, 404);
    });
});

test('a failed status read keeps the last document and marks it stale', async () => {
    const sources = fakeSources();
    await withConsole({ sources, readModelOptions: { statusFloorMs: 0 } }, async ({ url }) => {
        assert.equal((await getJson(url('/api/factories'))).body.stale, false);
        sources.state.status = new Error('pwsh exited with code 1');
        const { body } = await getJson(url('/api/factories'));
        assert.equal(body.stale, true);
        assert.equal(body.error.kind, 'status-read');
        assert.match(body.error.message, /exited with code 1/);
        assert.equal(body.document.projects.length, 4);
    });
});

test('one factory shows its event log read state, gaps and replayed statuses', async () => {
    const events = { [EXAMPLE_DATA]: { complete: false, passes: 50, events: [
        event(1, 'T-42', 'task.baseline', { toStatus: 'queued' }), event(2, 'T-43', 'task.queued', { toStatus: 'queued' }),
        event(5, 'T-42', 'task.awaiting-review', { toStatus: 'awaiting-review' }), event(null, 'T-43', 'worker-session.started'),
        event(6, 'T-43', 'task.running', { toStatus: 'running' }),
    ] } };
    await withConsole({ sources: fakeSources({ events }) }, async ({ url }) => {
        const { status, body } = await getJson(url('/api/factories/example-0a1b2c3d'));
        assert.equal(status, 200);
        assert.equal(body.project.name, 'example');
        assert.equal(body.events.complete, false);
        assert.equal(body.events.passes, 50);
        assert.deepEqual(body.events.gaps, [{ kind: 'missing', afterSeq: 2, beforeSeq: 5, missing: 2 }]);
        assert.equal(body.events.lastSeq, 6);
        assert.deepEqual(body.events.replayedStatuses, { 'T-42': 'awaiting-review', 'T-43': 'running' });
        assert.deepEqual(body.history.map((entry) => [entry.taskId, entry.status]), [['T-43', 'running'], ['T-42', 'awaiting-review']]);
        assert.equal((await getJson(url('/api/factories/nope-00000000'))).status, 404);
    });
});

test("a task's events carry the whole log's gaps inside the task's range", async () => {
    const events = { [EXAMPLE_DATA]: { complete: true, passes: 1, events: [
        event(3, 'T-42', 'task.queued', { toStatus: 'queued' }), event(4, 'T-43', 'task.queued', { toStatus: 'queued' }),
        event(7, 'T-42', 'task.running', { toStatus: 'running' }), event(8, 'T-43', 'task.running', { toStatus: 'running' }),
        event(10, 'T-43', 'task.blocked', { toStatus: 'blocked' }),
    ] } };
    await withConsole({ sources: fakeSources({ events }) }, async ({ url, sources }) => {
        const { body } = await getJson(url('/api/factories/example-0a1b2c3d/tasks/T-42/events'));
        assert.deepEqual(body.events.map((item) => item.seq), [3, 7]);
        assert.equal(body.replayedStatus, 'running');
        assert.equal(body.complete, true);
        assert.deepEqual(body.projectGaps.map((gap) => [gap.afterSeq, gap.beforeSeq]), [[0, 3], [4, 7], [8, 10]]);
        assert.deepEqual(body.gapsInTaskRange.map((gap) => [gap.afterSeq, gap.beforeSeq]), [[4, 7]]);
        assert.ok(sources.calls.some(([name, , taskId]) => name === 'events' && taskId === 'T-42'), 'the task read goes through -TaskId');
    });
});

test('an event read failure is shown, not hidden', async () => {
    const events = { [EXAMPLE_DATA]: new Error('Read-FactoryEvents failed: access denied') };
    await withConsole({ sources: fakeSources({ events }) }, async ({ url }) => {
        const factory = (await getJson(url('/api/factories/example-0a1b2c3d'))).body;
        assert.equal(factory.events.error.kind, 'events-read');
        assert.equal(factory.events.complete, false);
        const task = (await getJson(url('/api/factories/example-0a1b2c3d/tasks/T-42/events'))).body;
        assert.match(task.error.message, /access denied/);
    });
});

test('a conversation page reconciles first and lists every session problem', () => withConsole({}, async ({ url, sources }) => {
    const { status, body } = await getJson(url('/api/factories/example-0a1b2c3d/tasks/T-42/conversation?offset=0&limit=2'));
    assert.equal(status, 200);
    const order = sources.calls.map(([name]) => name).filter((name) => name === 'reconcile' || name === 'sessions');
    assert.deepEqual(order, ['reconcile', 'sessions']);
    assert.deepEqual(sources.calls.find(([name]) => name === 'sessions')[1], { repositoryPath: 'C:\\src\\example', taskId: 'T-42', offset: 0, limit: 2 });
    assert.equal(body.reconcile.ran, true);
    assert.deepEqual(body.problems.map((problem) => [problem.kind, problem.sessionId]),
        [['partial-last-line', 'c1'], ['missing', 'c2'], ['rejected', 'x3'], ['unreadable', 'c4'], ['unscoped', 'g5']]);
    assert.match(body.problems.find((problem) => problem.kind === 'rejected').reason, /outside the allowed folders/);
    assert.deepEqual(body.conversation.paging, { offset: 0, limit: 2, returned: 2, total: 3, nextOffset: 2 });

    await getJson(url('/api/factories/example-0a1b2c3d/tasks/T-42/conversation?offset=2&limit=2'));
    assert.equal(sources.calls.filter(([name]) => name === 'reconcile').length, 1, 'reconciliation is throttled');
}));

test('a task without an index and a factory without a repository are reported', async () => {
    const conversation = { taskId: 'T-43', indexed: false, sessions: [], missing: [], unscoped: [], paging: { offset: 0, limit: 100, returned: 0, total: 0, nextOffset: null }, messages: [] };
    await withConsole({ sources: fakeSources({ conversation }) }, async ({ url, sources }) => {
        const indexed = (await getJson(url('/api/factories/example-0a1b2c3d/tasks/T-43/conversation'))).body;
        assert.deepEqual(indexed.problems.map((problem) => problem.kind), ['not-indexed']);
        const quiet = (await getJson(url('/api/factories/quiet-11223344/tasks/T-1/conversation'))).body;
        assert.equal(quiet.error.kind, 'repository-unresolved');
        assert.ok(!sources.calls.some(([name, args]) => name === 'sessions' && args.taskId === 'T-1'));
    });
});

test('paging is validated', () => withConsole({}, async ({ url, sources }) => {
    for (const query of ['limit=0', 'limit=1001', 'offset=-1', 'offset=x', 'limit=2.5', 'offset=2147483648']) {
        assert.equal((await getJson(url(`/api/factories/example-0a1b2c3d/tasks/T-42/conversation?${query}`))).status, 400, query);
    }
    assert.equal((await getJson(url('/api/factories/example-0a1b2c3d/tasks/T-42/conversation?offset=2147483647'))).status, 200);
    assert.equal(sources.calls.find(([name]) => name === 'sessions')[1].offset, 2147483647);
}));

const spawned = (sources) => sources.calls.filter(([name]) => name === 'reconcile' || name === 'sessions');

test('a task ID that could be read as a parameter is refused before any read', () => withConsole({}, async ({ url, sources }) => {
    for (const taskId of ['-Command:help', '-Command', '--limit', '.hidden', 'T 1', 'T:1', 'T-42;x']) {
        for (const leaf of ['conversation', 'events']) {
            const { status, body } = await getJson(url(`/api/factories/example-0a1b2c3d/tasks/${encodeURIComponent(taskId)}/${leaf}`));
            assert.equal(status, 400, `${taskId} ${leaf}`);
            assert.equal(body.error.kind, 'task-id');
        }
    }
    assert.deepEqual(spawned(sources), []);
    assert.ok(!sources.calls.some(([name, , taskId]) => name === 'events' && taskId), 'no task event read');
}));

test('a task the factory does not know starts no child process', () => withConsole({}, async ({ url, sources }) => {
    const { status, body } = await getJson(url('/api/factories/example-0a1b2c3d/tasks/T-404/conversation'));
    assert.equal(status, 404);
    assert.match(body.error.message, /does not know task 'T-404'/);
    assert.equal((await getJson(url('/api/factories/nope-00000000/tasks/T-42/conversation'))).status, 404);
    assert.deepEqual(spawned(sources), [], 'neither factory status nor factory sessions ran');
}));

test('a finished task opens its conversation from the finished list or the event log', async () => {
    const status = structuredClone(fixture('status-v1.json'));
    status.projects[0].finishedTasks = [{ taskId: 'local:20261201-101010-0a0b0c0d', title: 'Archived export', status: 'done', finishedAt: '2026-12-01T10:10:10Z' }];
    const events = { [EXAMPLE_DATA]: { complete: true, passes: 1, events: [event(1, '9221713007953041', 'task.done', { toStatus: 'done' })] } };
    const sources = fakeSources({ status, events });
    await withConsole({ sources }, async ({ url }) => {
        for (const taskId of ['local:20261201-101010-0a0b0c0d', '9221713007953041']) {
            const { status: code, body } = await getJson(url(`/api/factories/example-0a1b2c3d/tasks/${encodeURIComponent(taskId)}/conversation`));
            assert.equal(code, 200, `${taskId}: ${JSON.stringify(body)}`);
            assert.equal(body.taskId, taskId);
        }
        assert.deepEqual(sources.calls.filter(([name]) => name === 'sessions').map(([, args]) => args.taskId), ['local:20261201-101010-0a0b0c0d', '9221713007953041']);
        const before = spawned(sources).length;
        assert.equal((await getJson(url('/api/factories/example-0a1b2c3d/tasks/local%3A20261201-0/conversation'))).status, 404, 'an ID the factory does not know');
        assert.equal(spawned(sources).length, before);
    });
});

test('task details come from factory inspect once per status of the task, for a known task only', async () => {
    const status = structuredClone(fixture('status-v1.json'));
    status.projects[0].finishedTasks = [{ taskId: 'local:20261201-101010-0a0b0c0d', title: 'Archived export', status: 'done', finishedAt: '2026-12-01T10:10:10Z' }];
    const inspect = ['\u256D\u2500 T-43 \u2500 Fix import', '\u251C\u2500 State: worker is running (running)', '\u251C\u2500 Reason: The worker asked a question.',
        '\u251C\u2500 Branch: factory-worker/t-43', '\u251C\u2500 Commit: 0123456789abcdef0123456789abcdef01234567',
        '\u251C\u2500 Worktree: C:\\src\\.claude-factory-worktrees\\example-0a1b2c3d\\worker-t-43', '\u251C\u2500 Review: approved', '\u2570\u2500 Next: factory go T-43'].join('\n');
    const sources = fakeSources({ status, inspect });
    await withConsole({ sources }, async ({ url, readModel }) => {
        const { status: code, body } = await getJson(url('/api/factories/example-0a1b2c3d/tasks/T-43/details'));
        assert.equal(code, 200);
        assert.deepEqual(body.details, { state: 'worker is running (running)', reason: 'The worker asked a question.', branch: 'factory-worker/t-43',
            commit: '0123456789abcdef0123456789abcdef01234567', worktree: 'C:\\src\\.claude-factory-worktrees\\example-0a1b2c3d\\worker-t-43', review: 'approved', reviewSummary: null, reviewFailed: null });
        await getJson(url('/api/factories/example-0a1b2c3d/tasks/T-43/details'));
        assert.equal(sources.calls.filter(([name]) => name === 'inspect').length, 1, 'the same status of the task is inspected once');
        assert.equal((await getJson(url(`/api/factories/example-0a1b2c3d/tasks/${encodeURIComponent('local:20261201-101010-0a0b0c0d')}/details`))).status, 200, 'a finished task opens too');
        assert.deepEqual(sources.calls.filter(([name]) => name === 'inspect').map(([, args]) => args.taskId), ['T-43', 'local:20261201-101010-0a0b0c0d']);
        // Another task changes the status document: the finished task is not inspected again.
        sources.state.status.generatedAt = '2026-12-17T16:00:00Z';
        sources.state.status.projects[0].state = sources.state.status.projects[0].state === 'idle' ? 'running' : 'idle';
        await readModel.refreshStatus();
        await getJson(url(`/api/factories/example-0a1b2c3d/tasks/${encodeURIComponent('local:20261201-101010-0a0b0c0d')}/details`));
        assert.equal(sources.calls.filter(([name]) => name === 'inspect').filter(([, args]) => args.taskId !== 'T-43').length, 1, 'a finished task keeps its details across status changes');
        const before = sources.calls.length;
        const unknown = await getJson(url('/api/factories/example-0a1b2c3d/tasks/T-404/details'));
        assert.equal(unknown.status, 404);
        assert.match(unknown.body.error.message, /does not know task 'T-404'/);
        assert.equal((await getJson(url('/api/factories/example-0a1b2c3d/tasks/-Yes/details'))).status, 400);
        assert.deepEqual(sources.calls.slice(before).filter(([name]) => name === 'inspect'), [], 'nothing is inspected for an unknown ID');
        sources.state.inspect = new Error('factory inspect failed: no such task');
        const failed = await getJson(url('/api/factories/example-0a1b2c3d/tasks/T-42/details'));
        assert.equal(failed.status, 200);
        assert.deepEqual([failed.body.details, failed.body.error.kind], [null, 'inspect-read'], 'a failed read is shown, not hidden');
    });
});

test('the API is read-only and shutdown needs the console token', () => withConsole({}, async (consoleApp) => {
    for (const method of ['POST', 'PUT', 'DELETE', 'PATCH']) {
        assert.equal((await rawRequest(consoleApp.port, { path: '/api/factories', method })).status, 405, method);
    }
    assert.equal((await rawRequest(consoleApp.port, { path: '/api/console/shutdown', method: 'POST' })).status, 403);
    assert.equal((await rawRequest(consoleApp.port, { path: '/api/console/shutdown', method: 'POST', headers: { 'X-Console-Token': 'wrong-token' } })).status, 403);
    assert.equal(consoleApp.shutdowns, 0);
    assert.equal((await rawRequest(consoleApp.port, { path: '/api/console/shutdown', method: 'POST', headers: { 'X-Console-Token': 'test-token' } })).status, 202);
    assert.equal(consoleApp.shutdowns, 1);
    assert.equal((await rawRequest(consoleApp.port, { path: '/api/questions' })).status, 404, 'no questions endpoint');
}));

test('the built interface is served with a strict policy and no path escapes', async () => {
    const staticDir = fs.mkdtempSync(path.join(os.tmpdir(), 'console-static-'));
    fs.mkdirSync(path.join(staticDir, 'assets'));
    fs.writeFileSync(path.join(staticDir, 'index.html'), '<!doctype html><div id="root"></div>');
    fs.writeFileSync(path.join(staticDir, 'assets', 'console.js'), 'console.log(1)');
    try {
        await withConsole({ staticDir }, async ({ port }) => {
            const page = await rawRequest(port, { path: '/' });
            assert.equal(page.status, 200);
            assert.match(page.headers['content-security-policy'], /default-src 'self'/);
            assert.match(page.text, /id="root"/);
            assert.match((await rawRequest(port, { path: '/assets/console.js' })).headers['content-type'], /javascript/);
            assert.equal((await rawRequest(port, { path: '/assets/missing.js' })).status, 404);
            assert.match((await rawRequest(port, { path: '/factory/anything' })).text, /id="root"/);
            // The icon a browser asks for by itself is an image, never the page.
            for (const icon of ['/favicon.ico', '/favicon.svg']) {
                const served = await rawRequest(port, { path: icon });
                assert.equal(served.status, 200, icon);
                assert.equal(served.headers['content-type'], 'image/svg+xml', icon);
                assert.match(served.text, /^<svg /, icon);
            }
            const escape = await rawRequest(port, { path: '/..%2f..%2fpackage.json' });
            assert.ok(escape.status === 404 || /id="root"/.test(escape.text), 'a path outside the interface is never served');
        });
    } finally {
        fs.rmSync(staticDir, { recursive: true, force: true });
    }
});
