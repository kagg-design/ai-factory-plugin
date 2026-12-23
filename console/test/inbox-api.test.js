import assert from 'node:assert/strict';
import http from 'node:http';
import path from 'node:path';
import test from 'node:test';
import { event, fakeSources, fixture, getJson, pairBrowser, rawRequest, startConsole } from './helpers.js';

const EXAMPLE_DATA = path.join('C:\\FactoryRuntime', 'projects', 'example-0a1b2c3d');
const RECORD = 'qr-1f0c9a2b3c4d5e6f';
const VERSION = '2026-12-19T10:05:00.0000000Z';
const ANSWER = { answers: [{ number: 1, choice: 'yes' }, { number: 2, choice: 'other', text: '300 seconds' }], note: 'Keep it simple.', expectedVersion: VERSION };

async function withConsole(options, body) {
    const consoleApp = await startConsole(options);
    try { await body(consoleApp); } finally { await consoleApp.close(); }
}

// A POST with a raw body. auth: the headers of a paired page (pairBrowser), or
// any other set; headers are added last and undefined drops one.
function post(port, target, { body = ANSWER, auth = {}, headers = {}, chunked = false } = {}) {
    const text = typeof body === 'string' ? body : JSON.stringify(body);
    const all = Object.fromEntries(Object.entries({ 'Content-Type': 'application/json', ...auth, ...headers }).filter(([, value]) => value !== undefined));
    return rawRequest(port, { path: target, method: 'POST', headers: all, body: text, chunked });
}

const answerPath = (recordId = RECORD, projectId = 'example-0a1b2c3d') => `/api/factories/${projectId}/questions/${recordId}/answer`;
const writes = (sources) => sources.calls.filter(([name]) => name === 'answer' || name === 'decide');

test('the inbox lists open records and GO items across factories, newest first', () => withConsole({}, async ({ url }) => {
    const { status, body } = await getJson(url('/api/inbox'));
    assert.equal(status, 200);
    assert.deepEqual(body.groups.map((group) => group.key), ['example-0a1b2c3d/T-43', 'example-0a1b2c3d/T-44', 'example-0a1b2c3d/T-42']);
    assert.equal(body.groups[0].records[0].questions[0].proposedAnswer, 'Yes, Redis 7');
    assert.equal(body.groups[2].decision.kind, 'go');
}));

test('an answer runs the CLI with the checked answers and returns the refreshed record', () => withConsole({}, async ({ port, sources }) => {
    const { headers: auth } = await pairBrowser(port);
    const response = await post(port, answerPath(), { auth });
    assert.equal(response.status, 200, JSON.stringify(response.body));
    assert.deepEqual(response.body.result, { recordId: RECORD, status: 'answered' });
    assert.equal(response.body.record.id, RECORD);
    assert.deepEqual(writes(sources), [['answer', { repositoryPath: 'C:\\src\\example', recordId: RECORD, note: 'Keep it simple.',
        answers: [{ number: 1, choice: 'yes', text: '' }, { number: 2, choice: 'other', text: '300 seconds' }] }]]);
}));

test('every refused answer runs no command', async () => {
    const sources = fakeSources();
    const list = sources.state.questions['C:\\src\\example'];
    list.records.push({ ...structuredClone(list.records[1]), id: 'qr-4c4c4c4c4c4c4c4c', status: 'answered', closeReason: 'answered' });
    await withConsole({ sources }, async ({ url, port }) => {
        const { headers: auth } = await pairBrowser(port);
        const cases = [
            ['missing token', answerPath(), { auth, headers: { 'X-Console-Write-Token': undefined } }, 403, 'token'],
            ['wrong token', answerPath(), { auth, headers: { 'X-Console-Write-Token': 'f'.repeat(64) } }, 403, 'token'],
            ['no paired cookie', answerPath(), { auth, headers: { Cookie: undefined } }, 401, 'unpaired'],
            ['unknown cookie', answerPath(), { auth, headers: { Cookie: `factory_console_${port}=${'a'.repeat(64)}` } }, 401, 'unpaired'],
            ['no Origin (a local script)', answerPath(), { auth, headers: { Origin: undefined } }, 403, 'browser-required'],
            ['no Sec-Fetch-Site', answerPath(), { auth, headers: { 'Sec-Fetch-Site': undefined } }, 403, 'browser-required'],
            ['cross-site Origin', answerPath(), { auth, headers: { Origin: 'https://example.com' } }, 403, 'identity'],
            ['cross-site fetch', answerPath(), { auth, headers: { 'Sec-Fetch-Site': 'cross-site' } }, 403, 'identity'],
            ['form post', answerPath(), { auth, headers: { 'Content-Type': 'application/x-www-form-urlencoded' } }, 415, 'content-type'],
            ['text body', answerPath(), { auth, headers: { 'Content-Type': 'text/plain' } }, 415, 'content-type'],
            ['oversize body', answerPath(), { auth, body: { ...ANSWER, note: 'x'.repeat(17 * 1024) } }, 413, 'body-size'],
            ['oversize chunked body', answerPath(), { auth, body: { ...ANSWER, note: 'x'.repeat(17 * 1024) }, chunked: true }, 413, 'body-size'],
            ['not JSON', answerPath(), { auth, body: '{"answers":' }, 400, 'body'],
            ['bad record ID', answerPath('qr-XYZ'), { auth }, 400, 'record-id'],
            ['option record ID', answerPath('-Command'), { auth }, 400, 'record-id'],
            ['unknown project', answerPath(RECORD, 'nope-00000000'), { auth }, 404, 'unknown-project'],
            ['no repository', answerPath(RECORD, 'quiet-11223344'), { auth }, 409, 'repository-unresolved'],
            ['old factory record', answerPath(RECORD, 'old-55667788'), { auth }, 409, 'orphaned'],
            ['GO to an old factory record', '/api/factories/old-55667788/tasks/T-90/decision', { auth, body: { decision: 'go', expectedVersion: 'awaiting-approval@2026-11-08T10:00:00Z' } }, 409, 'orphaned'],
            ['unknown record', answerPath('qr-9999999999999999'), { auth }, 404, 'unknown-record'],
            ['closed record', answerPath('qr-4c4c4c4c4c4c4c4c'), { auth, body: { answers: [{ number: 1, choice: 'yes' }], expectedVersion: list.records[1].updatedAt } }, 409, 'record-closed'],
            ['foreign record', answerPath('qr-3b3b3b3b3b3b3b3b'), { auth }, 403, 'ownership'],
            ['missing question', answerPath(), { auth, body: { ...ANSWER, answers: [{ number: 1, choice: 'yes' }] } }, 400, 'question-number'],
            ['unknown question', answerPath(), { auth, body: { ...ANSWER, answers: [...ANSWER.answers, { number: 9, choice: 'no' }] } }, 400, 'question-number'],
            ['bad choice', answerPath(), { auth, body: { ...ANSWER, answers: [{ number: 1, choice: 'maybe' }, { number: 2, choice: 'no' }] } }, 400, 'choice'],
            ['empty other', answerPath(), { auth, body: { ...ANSWER, answers: [{ number: 1, choice: 'yes' }, { number: 2, choice: 'other', text: '' }] } }, 400, 'text'],
            ['control character', answerPath(), { auth, body: { ...ANSWER, note: 'a\u0000b' } }, 400, 'text'],
            ['changed record', answerPath(), { auth, body: { ...ANSWER, expectedVersion: '2026-12-19T10:00:00.0000000Z' } }, 409, 'changed'],
            ['not answerable', answerPath('qr-2a2a2a2a2a2a2a2a'), { auth, body: { answers: [{ number: 1, choice: 'no' }], expectedVersion: '2026-12-18T08:00:00.0000000Z' } }, 409, 'not-answerable'],
        ];
        for (const [name, target, options, status, kind] of cases) {
            const response = await post(port, target, options);
            assert.equal(response.status, status, `${name}: ${JSON.stringify(response.body)}`);
            assert.equal(response.body.error.kind, kind, name);
        }
        assert.equal((await fetch(url(answerPath()), { method: 'PUT' })).status, 405);
    });
    assert.deepEqual(writes(sources), []);
});

test('a CLI refusal is a 409 with its message', async () => {
    const sources = fakeSources({ answer: () => { throw Object.assign(new Error('factory question answer failed: Stale answer refused: moved.'), { kind: 'cli', exitCode: 1 }); } });
    await withConsole({ sources }, async ({ port }) => {
        const response = await post(port, answerPath(), { auth: (await pairBrowser(port)).headers });
        assert.equal(response.status, 409);
        assert.equal(response.body.error.kind, 'cli');
        assert.match(response.body.error.message, /Stale answer refused/);
    });
});

test('a write that outlives its timeout is reported as running and keeps its item busy until it exits', async () => {
    let finish;
    const exited = new Promise((resolve) => { finish = resolve; });
    let calls = 0;
    const timeout = () => Object.assign(new Error('pwsh did not finish within 300 s.'), { kind: 'timeout', exited });
    const sources = fakeSources({ answer: () => { calls++; if (calls === 1) throw timeout(); return { recordId: RECORD, status: 'answered' }; },
        decide: () => { throw timeout(); } });
    await withConsole({ sources }, async ({ port }) => {
        const { headers: auth } = await pairBrowser(port);
        const first = await post(port, answerPath(), { auth });
        assert.equal(first.status, 202, first.text);
        assert.equal(first.body.running, true);
        assert.match(first.body.message, /still running/);
        const again = await post(port, answerPath(), { auth });
        assert.equal(again.status, 409);
        assert.equal(again.body.error.kind, 'in-progress', 'no second CLI starts while the first runs');
        const target = '/api/factories/example-0a1b2c3d/tasks/T-42/decision';
        const go = await post(port, target, { auth, body: { decision: 'go', expectedVersion: 'awaiting-approval@2026-12-17T15:00:00Z' } });
        assert.equal(go.status, 202);
        const stale = await post(port, target, { auth, body: { decision: 'go', expectedVersion: 'some-other@version' } });
        assert.equal(stale.body.error.kind, 'in-progress', 'the decision lock comes before the status read and checks');
        finish();
        await exited;
        await new Promise((resolve) => setTimeout(resolve, 50));
        const after = await post(port, answerPath(), { auth });
        assert.equal(after.status, 200, after.text);
        assert.equal(calls, 2);
    });
});

test('a paired page can GO and reject a task waiting on GO or MY CALL, as shown', () => withConsole({}, async ({ url, port, sources }) => {
    const { headers: auth } = await pairBrowser(port);
    const target = '/api/factories/example-0a1b2c3d/tasks/T-42/decision';
    const version = 'awaiting-approval@2026-12-17T15:00:00Z';
    assert.equal((await post(port, target, { auth, body: { decision: 'go', expectedVersion: 'my-call@x' } })).body.error.kind, 'changed');
    assert.equal((await post(port, '/api/factories/example-0a1b2c3d/tasks/T-43/decision', { auth, body: { decision: 'go', expectedVersion: version } })).body.error.kind, 'not-waiting');
    assert.equal((await post(port, target, { body: { decision: 'go', expectedVersion: version } })).status, 403, 'an unpaired local client cannot GO');
    assert.equal((await post(port, target, { auth, headers: { Cookie: undefined }, body: { decision: 'go', expectedVersion: version } })).status, 401);
    assert.equal((await post(port, target, { auth, body: { decision: 'merge', expectedVersion: version } })).body.error.kind, 'decision');
    assert.deepEqual(writes(sources), []);
    const go = await post(port, target, { auth, body: { decision: 'go', expectedVersion: version } });
    assert.equal(go.status, 200);
    assert.deepEqual(go.body.result, { output: 'go done' });
    const reject = await post(port, target, { auth, body: { decision: 'reject', reason: 'Not this sprint', expectedVersion: version } });
    assert.equal(reject.status, 200);
    assert.deepEqual(writes(sources).map(([, args]) => [args.decision, args.reason]), [['go', ''], ['reject', 'Not this sprint']]);
    const details = await getJson(url('/api/factories/example-0a1b2c3d/tasks/T-42/decision'));
    assert.equal(details.body.version, version);
}));

test('GO details, the conversation and a decision accept native local and incident task IDs', async () => {
    const status = structuredClone(fixture('status-v1.json'));
    const example = status.projects.find((project) => project.projectId === 'example-0a1b2c3d');
    const ids = ['local:20260913-153041-6d37f6b0', 'incident:0f1e2d3c4b5a6978', '9221713007953041'];
    for (const taskId of ids) example.tasks.push({ ...structuredClone(example.tasks[0]), taskId, title: `Task ${taskId}` });
    const sources = fakeSources({ status, inspect: '\u251C\u2500 Plan summary: Ship it\n' });
    await withConsole({ sources }, async ({ port, url }) => {
        const { headers: auth } = await pairBrowser(port);
        for (const taskId of ids) {
            const base = `/api/factories/example-0a1b2c3d/tasks/${encodeURIComponent(taskId)}`;
            const details = await getJson(url(`${base}/decision`));
            assert.equal(details.status, 200, `${taskId}: ${JSON.stringify(details.body)}`);
            assert.equal(details.body.details.planSummary, 'Ship it');
            assert.equal((await getJson(url(`${base}/conversation`))).status, 200, taskId);
            const go = await post(port, `${base}/decision`, { auth, body: { decision: 'go', expectedVersion: details.body.version } });
            assert.equal(go.status, 200, `${taskId}: ${go.text}`);
        }
        assert.deepEqual(writes(sources).map(([, args]) => args.taskId), ids);
        assert.deepEqual(sources.calls.filter(([name]) => name === 'inspect').map(([, args]) => args.taskId), ids);
        for (const bad of ['local%3A', 'local%3A-x', 'a%3Ab%3Ac', 'Local%3A1']) {
            const refused = await getJson(url(`/api/factories/example-0a1b2c3d/tasks/${bad}/decision`));
            assert.deepEqual([refused.status, refused.body.error.kind], [400, 'task-id'], bad);
            assert.equal((await post(port, `/api/factories/example-0a1b2c3d/tasks/${bad}/decision`, { auth, body: { decision: 'go', expectedVersion: 'x' } })).status, 400, bad);
        }
        assert.equal(writes(sources).length, ids.length, 'a refused ID runs no command');
    });
});

test('a question-record event reaches the stream as a questions change', async () => {
    const events = { [EXAMPLE_DATA]: { complete: true, passes: 1, events: [event(1, 'T-43', 'task.blocked')] } };
    const sources = fakeSources({ events, probe: { projects: { 'example-0a1b2c3d': { state: 's1', events: 'e1' } }, homes: {} } });
    await withConsole({ sources, readModelOptions: { statusFloorMs: 60_000 } }, async ({ port }) => {
        const seen = [];
        const done = new Promise((resolve, reject) => {
            const timer = setTimeout(() => reject(new Error(`no questions message: ${seen.join(',')}`)), 5000);
            const request = http.get({ host: '127.0.0.1', port, path: '/api/stream' }, (response) => {
                response.setEncoding('utf8');
                response.on('data', (chunk) => {
                    for (const match of chunk.matchAll(/event: (\S+)\ndata: (.*)\n/g)) {
                        seen.push(match[1]);
                        if (match[1] === 'events' && seen.filter((type) => type === 'events').length === 1) {
                            events[EXAMPLE_DATA].events.push(event(null, 'T-43', 'question-record.asked', { eventId: 'e-asked' }));
                            sources.state.probe = { projects: { 'example-0a1b2c3d': { state: 's1', events: 'e2' } }, homes: {} };
                        }
                        if (match[1] === 'questions') { clearTimeout(timer); request.destroy(); resolve(JSON.parse(match[2])); }
                    }
                });
            });
            request.on('error', (error) => { if (error.code !== 'ECONNRESET') reject(error); });
        });
        assert.deepEqual(await done, { projectId: 'example-0a1b2c3d' });
    });
});

test('an inbox answer records the answer only: no GO, approval or decision runs with it', async () => {
    // The record belongs to T-42, which waits for GO, and to nothing else.
    const questions = structuredClone(fixture('questions-v1.json'));
    questions.records.find((record) => record.id === RECORD).taskId = 'T-42';
    const sources = fakeSources({ questions: { 'C:\\src\\example': questions } });
    await withConsole({ sources }, async ({ port, url }) => {
        const { headers } = await pairBrowser(port);
        // An answer body cannot carry a decision.
        for (const extra of [{ decision: 'go' }, { approve: true }, { go: true }]) {
            const refused = await post(port, answerPath(), { body: { ...ANSWER, ...extra }, auth: headers });
            assert.equal(refused.status, 400, refused.text);
        }
        assert.deepEqual(writes(sources), []);
        const answered = await post(port, answerPath(), { auth: headers });
        assert.equal(answered.status, 200, answered.text);
        assert.deepEqual(writes(sources).map(([name]) => name), ['answer'], 'exactly one write: factory question answer');
        assert.deepEqual(Object.keys(writes(sources)[0][1]).sort(), ['answers', 'note', 'recordId', 'repositoryPath']);
        const task = (await getJson(url('/api/factories'))).body.document.projects[0].tasks.find((item) => item.taskId === 'T-42');
        assert.deepEqual([task.stage, task.waitingOn], ['awaiting-approval', 'go'], 'the task still waits for the operator\'s GO');
    });
});
