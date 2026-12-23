import assert from 'node:assert/strict';
import test from 'node:test';
import { ConversationStore } from '../server/conversation-store.js';
import { ReadModel } from '../server/read-model.js';
import { fakeSources, fixture, getJson, pagedConversation, rawRequest, startConsole } from './helpers.js';

const BASE = '/api/factories/example-0a1b2c3d';

function message(index, sessionId = 'c1', extra = {}) {
    return {
        anchor: `${sessionId}:0:${index + 1}`, sessionRole: sessionId.startsWith('o') ? 'orchestrator' : 'worker', engine: 'claude', attempt: 1, sessionId,
        role: index % 2 ? 'user' : 'assistant', timestamp: new Date(Date.UTC(2026, 11, 1, 10, 0, index)).toISOString(), text: `turn ${index}`, tools: [], ...extra,
    };
}

// T-42 holds 2500 messages, so a whole read takes three `factory sessions` pages.
function conversations() {
    const t42 = Array.from({ length: 2500 }, (_, index) => message(index));
    t42[10] = message(10, 'c1', { text: 'The Needle is here' });
    t42[2200] = message(2200, 'c1', { text: '', tools: [{ name: 'Bash', input: 'grep -n needle file', outputLength: 40 }] });
    t42[1500] = message(1500, 'c1', { text: 'a.*b literal' });
    const t43 = [message(0, 'o6', { text: 'needle in the orchestrator' }), message(1, 'o6')];
    const readers = { 'T-42': pagedConversation(t42), 'T-43': pagedConversation(t43) };
    return (args) => readers[args.taskId](args);
}

async function withConsole(options, body) {
    const consoleApp = await startConsole({ sources: fakeSources({ conversation: conversations() }), ...options });
    try { await body(consoleApp); } finally { await consoleApp.close(); }
}

test('search reads every page and every listed task, and links each match', () => withConsole({}, async ({ url, sources }) => {
    const { status, body } = await getJson(url(`${BASE}/search?q=NEEDLE`));
    assert.equal(status, 200);
    assert.equal(body.complete, true);
    assert.deepEqual(body.results.map((result) => [result.taskId, result.anchor, result.role]),
        [['T-42', 'c1:0:11', 'assistant'], ['T-42', 'c1:0:2201', 'assistant'], ['T-43', 'o6:0:1', 'assistant']]);
    const [first] = body.results;
    assert.equal(first.sessionId, 'c1');
    assert.equal(first.timestamp, '2026-12-01T10:00:10.000Z');
    assert.equal(first.snippet, 'The Needle is here');
    assert.deepEqual(body.tasks.map((task) => [task.taskId, task.state, task.messages, task.matches]), [['T-42', 'searched', 2500, 2], ['T-43', 'searched', 2, 1]]);
    const pages = sources.calls.filter(([name, args]) => name === 'sessions' && args.taskId === 'T-42').map(([, args]) => [args.offset, args.limit]);
    assert.deepEqual(pages, [[0, 1000], [1000, 1000], [2000, 1000]]);
    assert.equal(sources.calls.filter(([name]) => name === 'reconcile').length, 1, 'reconciled first, once');

    const one = (await getJson(url(`${BASE}/search?q=needle&taskId=T-43`))).body;
    assert.deepEqual(one.results.map((result) => result.anchor), ['o6:0:1']);
    assert.equal((await getJson(url(`${BASE}/search?q=a.*b`))).body.paging.total, 1, 'the query is literal text');
    assert.equal((await getJson(url(`${BASE}/search?q=a.%2Bb`))).body.paging.total, 0);
    assert.equal(sources.calls.filter(([name, args]) => name === 'sessions' && args.taskId === 'T-42').length, 3, 'later searches use memory');
}));

test('search results are bounded and paged', () => withConsole({}, async ({ url }) => {
    const all = (await getJson(url(`${BASE}/search?q=turn&taskId=T-42&limit=100`))).body;
    assert.equal(all.results.length, 100);
    assert.deepEqual(all.paging, { offset: 0, limit: 100, returned: 100, total: 2497, nextOffset: 100 });
    const last = (await getJson(url(`${BASE}/search?q=turn&taskId=T-42&limit=100&offset=2400`))).body;
    assert.deepEqual(last.paging, { offset: 2400, limit: 100, returned: 97, total: 2497, nextOffset: null });
    assert.equal((await getJson(url(`${BASE}/search?q=turn`))).body.paging.limit, 20, 'the default limit');
}));

test('search parameters are validated before anything is read', () => withConsole({}, async ({ url, sources }) => {
    const long = 'x'.repeat(201);
    for (const [query, kind] of [['', 'query'], ['q=', 'query'], ['q=%20%20', 'query'], [`q=${long}`, 'query'], ['q=a&limit=0', 'paging'], ['q=a&limit=101', 'paging'],
        ['q=a&offset=-1', 'paging'], ['q=a&offset=x', 'paging'], ['q=a&taskId=-Command', 'task-id'], ['q=a&taskId=T%201', 'task-id']]) {
        const { status, body } = await getJson(url(`${BASE}/search?${query}`));
        assert.equal(status, 400, query);
        assert.equal(body.error.kind, kind, query);
    }
    assert.equal((await getJson(url(`${BASE}/search?q=${'x'.repeat(200)}&limit=100`))).status, 200, '200 characters are allowed');
    assert.equal((await getJson(url('/api/factories/nope-00000000/search?q=a'))).status, 404);
    const unknown = await getJson(url(`${BASE}/search?q=a&taskId=T-404`));
    assert.equal(unknown.status, 404);
    assert.match(unknown.body.error.message, /does not know task 'T-404'/);
    assert.ok(!sources.calls.some(([name, args]) => name === 'sessions' && args.taskId === 'T-404'));
    const quiet = (await getJson(url('/api/factories/quiet-11223344/search?q=a'))).body;
    assert.equal(quiet.error.kind, 'repository-unresolved');
}));

test('search is GET-only and refuses cross-site requests', () => withConsole({}, async ({ port, sources }) => {
    const path = `${BASE}/search?q=needle`;
    assert.equal((await rawRequest(port, { path, method: 'POST' })).status, 405);
    assert.equal((await rawRequest(port, { path, headers: { 'Sec-Fetch-Site': 'cross-site' } })).status, 403);
    assert.equal((await rawRequest(port, { path, headers: { Origin: 'http://example.invalid' } })).status, 403);
    assert.equal((await rawRequest(port, { path, headers: { Host: 'example.invalid' } })).status, 403);
    assert.ok(!sources.calls.some(([name]) => name === 'sessions'), 'a refused request reads nothing');
}));

test('a factory search also reads the recently finished tasks and names every task it searched', async () => {
    const status = structuredClone(fixture('status-v1.json'));
    const finished = Array.from({ length: 12 }, (_, index) => ({ taskId: `local:20261201-1010${String(index).padStart(2, '0')}-0a0b0c0d`, title: `Done ${index}`, status: 'done', finishedAt: null }));
    status.projects[0].finishedTasks = finished;
    const read = conversations();
    const sources = fakeSources({ status, conversation: (args) => (args.taskId.startsWith('local:') ? pagedConversation([message(0, 'c1', { text: `needle of ${args.taskId}` })])(args) : read(args)) });
    await withConsole({ sources }, async ({ url }) => {
        const { body } = await getJson(url(`${BASE}/search?q=needle`));
        assert.equal(body.complete, true);
        assert.deepEqual(body.tasks.map((task) => [task.taskId, task.title, task.finished]),
            [['T-42', 'Add export', false], ['T-43', 'Fix import', false], ...finished.slice(0, 10).map((task) => [task.taskId, task.title, true])]);
        assert.ok(body.results.some((result) => result.taskId === finished[0].taskId));
        const older = await getJson(url(`${BASE}/search?q=needle&taskId=${encodeURIComponent(finished[11].taskId)}`));
        assert.equal(older.status, 200, 'a single older finished task can still be searched');
        assert.deepEqual(older.body.tasks.map((task) => task.state), ['searched']);
    });
});

test('a search that outlasts its budget lists pending tasks and finds them later', async () => {
    let release;
    const gate = new Promise((resolve) => { release = resolve; });
    const read = conversations();
    const conversation = async (args) => { if (args.taskId === 'T-43') await gate; return read(args); };
    await withConsole({ sources: fakeSources({ conversation }), readModelOptions: { searchBudgetMs: 50 } }, async ({ url }) => {
        const first = (await getJson(url(`${BASE}/search?q=needle`))).body;
        assert.equal(first.complete, false);
        assert.deepEqual(first.tasks.map((task) => [task.taskId, task.state]), [['T-42', 'searched'], ['T-43', 'pending']]);
        release();
        await new Promise((resolve) => setTimeout(resolve, 20));
        const second = (await getJson(url(`${BASE}/search?q=needle`))).body;
        assert.equal(second.complete, true);
        assert.equal(second.paging.total, 3);
    });
});

// Six tasks whose reads take 9 s each on a simulated clock: together they
// outlast the 30 s store lifetime and the 15 s reconcile throttle.
test('a factory search whose reads outlast the cache lifetime completes and reads each task once', async () => {
    let clock = 0;
    const status = fixture('status-v1.json');
    const [example] = status.projects;
    example.tasks = Array.from({ length: 6 }, (_, index) => ({ ...example.tasks[0], taskId: `T-${index + 1}` }));
    status.projects.push({ ...example, projectId: 'empty-0e0e0e0e', tasks: [] });
    const conversation = async ({ taskId, offset, limit }) => {
        await new Promise((resolve) => setTimeout(resolve, 15));
        clock += 9_000;
        return pagedConversation([message(0, 'c1', { text: `needle of ${taskId}` })])({ offset, limit });
    };
    const sources = fakeSources({ status, conversation });
    const model = new ReadModel({ sources, now: () => clock, conversationStore: new ConversationStore({ now: () => clock }), searchBudgetMs: 10 });
    let answer;
    let asked = 0;
    for (; asked < 40; asked++) {
        answer = await model.search('example-0a1b2c3d', { query: asked % 2 ? 'needle' : 'NEEDLE' });
        if (answer.complete) break;
        const one = await model.search('example-0a1b2c3d', { query: 'needle', taskId: 'T-6' });
        assert.equal(one.tasks.length, 1, 'a task search while the factory search runs joins it');
    }
    assert.equal(answer.complete, true, `complete after ${asked} repeats`);
    assert.equal(answer.paging.total, 6);
    assert.deepEqual(answer.tasks.map((task) => task.state), Array(6).fill('searched'));
    const reads = sources.calls.filter(([name]) => name === 'sessions').map(([, args]) => args.taskId);
    assert.deepEqual(reads, ['T-1', 'T-2', 'T-3', 'T-4', 'T-5', 'T-6'], 'each task is read once');
    assert.equal(sources.calls.filter(([name]) => name === 'reconcile').length, 1, 'repeats do not reconcile');
    assert.equal((await model.search('example-0a1b2c3d', { query: 'of T-3' })).paging.total, 1, 'a new query uses the finished job');
    assert.equal(sources.calls.filter(([name]) => name === 'sessions').length, 6);
    clock += 30_000;
    await model.search('example-0a1b2c3d', { query: 'needle', budgetMs: 1_000 });
    assert.equal(sources.calls.filter(([name]) => name === 'sessions').length, 12, 'an expired job is replaced by a new one');
    const empty = await model.search('empty-0e0e0e0e', { query: 'needle' });
    assert.deepEqual([empty.complete, empty.paging.total], [true, 0]);
    assert.equal(sources.calls.filter(([name, path]) => name === 'reconcile' && path === example.repositoryPath).length, 2, 'a factory without tasks is not reconciled');
    assert.equal(sources.calls.filter(([name]) => name === 'reconcile').length, 2);
});

test('a failed task read is reported and not hidden among the results', async () => {
    const read = conversations();
    const conversation = (args) => (args.taskId === 'T-43' ? new Error('factory sessions failed: access denied') : read(args));
    await withConsole({ sources: fakeSources({ conversation }) }, async ({ url }) => {
        const body = (await getJson(url(`${BASE}/search?q=needle`))).body;
        assert.deepEqual(body.tasks.map((task) => [task.taskId, task.state]), [['T-42', 'searched'], ['T-43', 'error']]);
        assert.match(body.tasks[1].error.message, /access denied/);
    });
});

test('an anchor opens the page that holds it, on any page', () => withConsole({}, async ({ url }) => {
    const page = (await getJson(url(`${BASE}/tasks/T-42/conversation?anchor=${encodeURIComponent('c1:0:1734')}&limit=50`))).body;
    assert.deepEqual(page.anchor, { anchor: 'c1:0:1734', found: true, message: 'c1:0:1734' });
    assert.equal(page.conversation.paging.offset, 1700);
    assert.ok(page.conversation.messages.some((item) => item.anchor === 'c1:0:1734'));
    const unknown = (await getJson(url(`${BASE}/tasks/T-42/conversation?anchor=c9%3A0%3A1&limit=50`))).body;
    assert.deepEqual(unknown.anchor, { anchor: 'c9:0:1', found: false, message: null });
    assert.equal(unknown.conversation.paging.offset, 0, 'an unknown anchor opens at the start');
    const event = (await getJson(url(`${BASE}/tasks/T-43/conversation?session=o6&at=2026-12-01T10:00:05Z`))).body;
    assert.deepEqual(event.anchor, { session: 'o6', at: '2026-12-01T10:00:05Z', found: true, message: 'o6:0:2' });
    const tail = (await getJson(url(`${BASE}/tasks/T-42/conversation?tail=1&limit=300`))).body;
    assert.deepEqual(tail.conversation.paging, { offset: 2400, limit: 300, returned: 100, total: 2500, nextOffset: null });
}));

test('a linked page comes from the whole read it was found in; once that expires, the new read', async () => {
    let list = Array.from({ length: 120 }, (_, index) => message(index));
    const conversation = (args) => pagedConversation(list)(args);
    let clock = 0;
    const conversationStore = new ConversationStore({ ttlMs: 1000, now: () => clock });
    await withConsole({ sources: fakeSources({ conversation }), readModelOptions: { conversationStore } }, async ({ url }) => {
        assert.equal((await getJson(url(`${BASE}/tasks/T-42/conversation?anchor=c1%3A0%3A100&limit=50`))).body.conversation.paging.offset, 50);
        list = [...Array.from({ length: 60 }, (_, index) => message(index, 'c0')), ...list];
        const same = (await getJson(url(`${BASE}/tasks/T-42/conversation?anchor=c1%3A0%3A100&limit=50`))).body;
        assert.deepEqual([same.anchor.found, same.conversation.paging.offset], [true, 50], 'one consistent snapshot while it is fresh');
        clock = 1000;
        const moved = (await getJson(url(`${BASE}/tasks/T-42/conversation?anchor=c1%3A0%3A100&limit=50`))).body;
        assert.deepEqual([moved.anchor.found, moved.conversation.paging.offset], [true, 150]);
    });
});

test('pages that a fresh whole read holds start no more factory sessions runs', () => withConsole({}, async ({ url, sources }) => {
    const sessions = (taskId) => sources.calls.filter(([name, args]) => name === 'sessions' && args.taskId === taskId).map(([, args]) => [args.offset, args.limit]);
    const linked = (await getJson(url(`${BASE}/tasks/T-42/conversation?anchor=${encodeURIComponent('c1:0:1734')}&limit=50`))).body;
    assert.equal(linked.conversation.messages.length, 50);
    assert.deepEqual(linked.notices.map((notice) => notice.kind), ['untimed', 'skipped-lines', 'no-reviewer-entries'], 'the index notices come with it');
    for (const offset of [1750, 1650, 2450]) await getJson(url(`${BASE}/tasks/T-42/conversation?offset=${offset}&limit=50`));
    assert.deepEqual(sessions('T-42'), [[0, 1000], [1000, 1000], [2000, 1000]], 'only the whole read ran');
    const end = (await getJson(url(`${BASE}/tasks/T-42/conversation?offset=2500&limit=50`))).body;
    assert.equal(end.conversation.paging.returned, 0);
    assert.deepEqual(sessions('T-42').at(-1), [2500, 50], 'a page at the end is read live, for new messages');

    const tail = (await getJson(url(`${BASE}/tasks/T-43/conversation?tail=1&limit=50`))).body;
    assert.deepEqual(tail.conversation.paging, { offset: 0, limit: 50, returned: 2, total: 2, nextOffset: null });
    await getJson(url(`${BASE}/tasks/T-43/conversation?anchor=o6%3A0%3A2&limit=50`));
    assert.deepEqual(sessions('T-43'), [[0, 1000]], 'a one-page conversation is read once for its tail and kept');
}));

test('the tail of a long conversation without a whole read costs two page reads', () => withConsole({}, async ({ url, sources }) => {
    const tail = (await getJson(url(`${BASE}/tasks/T-42/conversation?tail=1&limit=300`))).body;
    assert.deepEqual(tail.conversation.paging, { offset: 2400, limit: 300, returned: 100, total: 2500, nextOffset: null });
    assert.deepEqual(sources.calls.filter(([name]) => name === 'sessions').map(([, args]) => [args.offset, args.limit]), [[0, 1000], [2400, 300]]);
}));

test('a link whose whole read fails opens the first page and says why', async () => {
    const read = conversations();
    const conversation = (args) => (args.offset === 1000 ? new Error('factory sessions failed: timed out') : read(args));
    await withConsole({ sources: fakeSources({ conversation }) }, async ({ url }) => {
        const body = (await getJson(url(`${BASE}/tasks/T-42/conversation?anchor=${encodeURIComponent('c1:0:1734')}&limit=50`))).body;
        assert.equal(body.error, null);
        assert.equal(body.conversation.paging.offset, 0);
        assert.equal(body.anchor.found, false);
        assert.equal(body.anchor.error.kind, 'sessions-read');
        assert.match(body.anchor.error.message, /timed out/);
    });
});

test('conversation targets are validated', () => withConsole({}, async ({ url }) => {
    for (const query of ['anchor=', `anchor=${'a'.repeat(301)}`, 'anchor=a%0Ab', 'session=-x', 'session=o6&at=yesterday', 'at=2026-12-01T10:00:00Z',
        'tail=yes', 'anchor=a&tail=1', 'anchor=a&session=o6', 'session=o6&at=1', 'session=o6&at=2026-12-01', 'session=o6&at=2026-12-01T10:00Z',
        'session=o6&at=2026-12-01T10:00:00', 'session=o6&at=Mon%2C%2001%20Dec%202026%2010%3A00%3A00%20GMT', 'session=o6&at=2026-13-45T10:00:00Z']) {
        const { status, body } = await getJson(url(`${BASE}/tasks/T-42/conversation?${query}`));
        assert.equal(status, 400, query);
        assert.equal(body.error.kind, 'target', query);
    }
    for (const at of ['2026-12-01T10:00:05Z', '2026-12-20T00:13:15.9429314Z', '2026-12-01T12:00:05%2B02:00']) {
        assert.equal((await getJson(url(`${BASE}/tasks/T-43/conversation?session=o6&at=${at}`))).status, 200, at);
    }
}));

test('a conversation page lists the index limits as notices', () => withConsole({ sources: fakeSources() }, async ({ url }) => {
    const body = (await getJson(url(`${BASE}/tasks/T-42/conversation`))).body;
    assert.deepEqual(body.notices.map((notice) => notice.kind), ['untimed', 'skipped-lines', 'no-reviewer-entries']);
    assert.deepEqual(body.problems.map((problem) => problem.kind), ['partial-last-line', 'missing', 'rejected', 'unreadable', 'unscoped']);
    assert.equal(body.anchor, null);
}));
