import assert from 'node:assert/strict';
import fs from 'node:fs';
import test from 'node:test';
import {
    ConversationStore, describeMatch, findMatches, locateMessage, pageFits, pageOf, readWholeConversation, searchMessages, snippetAround,
} from '../server/conversation-store.js';
import { pagedConversation } from './fixtures.js';

const pages = (messages) => {
    const calls = [];
    const read = async ({ offset, limit }) => { calls.push([offset, limit]); return pagedConversation(messages)({ offset, limit }); };
    return { read, calls };
};

const message = (index, extra = {}) => ({
    anchor: `c1:0:${index + 1}`, sessionRole: 'worker', engine: 'claude', attempt: 1, sessionId: 'c1', role: 'assistant',
    timestamp: new Date(Date.UTC(2026, 11, 1, 10, 0, index)).toISOString(), text: `step ${index}`, tools: [], ...extra,
});

test('a whole conversation is read page by page until nextOffset is null', async () => {
    const list = Array.from({ length: 2345 }, (_, index) => message(index));
    const { read, calls } = pages(list);
    const whole = await readWholeConversation(read);
    assert.deepEqual(calls, [[0, 1000], [1000, 1000], [2000, 1000]]);
    assert.equal(whole.total, 2345);
    assert.equal(whole.truncated, false);
    assert.equal(whole.meta.indexed, true);
    assert.equal(whole.meta.messages, undefined, 'the last page is not kept twice');
    assert.equal(whole.messages[2344].anchor, 'c1:0:2345');
});

test('a whole read stops at the message bound and says so', async () => {
    const { read } = pages(Array.from({ length: 2500 }, (_, index) => message(index)));
    const whole = await readWholeConversation(read, { maxMessages: 1000 });
    assert.equal(whole.total, 1000);
    assert.equal(whole.truncated, true);
});

test('search matches literal text case-insensitively, never as a pattern', () => {
    const list = [
        message(0, { text: 'Run a.*b here' }), message(1, { text: 'aXXb is not a match' }),
        message(2, { text: '', tools: [{ name: 'Bash', input: 'grep -n "(unclosed" file', outputLength: 3 }] }),
        message(3, { text: 'CHECKING the TREE' }),
    ];
    assert.deepEqual(searchMessages(list, 'a.*b').map((match) => match.index), [0]);
    assert.deepEqual(searchMessages(list, '(unclosed').map((match) => [match.index, match.field]), [[2, 'tool']]);
    const [hit] = searchMessages(list, 'checking the tree');
    assert.equal(hit.anchor, 'c1:0:4');
    assert.equal(hit.snippet, 'CHECKING the TREE');
    assert.deepEqual(Object.keys(hit).sort(), ['anchor', 'field', 'index', 'role', 'sessionId', 'sessionRole', 'snippet', 'timestamp']);
});

test('a snippet is short, on one line and marks what it cut', () => {
    const text = `${'a'.repeat(100)}\nneedle\n${'b'.repeat(100)}`;
    const snippet = snippetAround(text, 101, 6);
    assert.ok(snippet.startsWith('...') && snippet.endsWith('...'));
    assert.ok(snippet.includes(' needle '));
    assert.ok(snippet.length <= 6 + 2 * 60 + 6);
});

test('a link finds its message by anchor or by session and time', () => {
    const list = [message(0), message(1, { sessionId: 'c2', anchor: 'c2:0:1' }), message(2, { sessionId: 'c2', anchor: 'c2:0:2' }), message(3)];
    assert.equal(locateMessage(list, { anchor: 'c2:0:2' }), 2);
    assert.equal(locateMessage(list, { anchor: 'c9:0:1' }), -1);
    assert.equal(locateMessage(list, { session: 'c2', at: list[1].timestamp }), 1, 'the last message at or before the time');
    assert.equal(locateMessage(list, { session: 'c2', at: '2026-12-01T09:00:00Z' }), 1, 'else the first message of the session');
    assert.equal(locateMessage(list, { session: 'c2' }), 1);
    assert.equal(locateMessage(list, { session: 'zz' }), -1);
});

test('the store shares one read per key, expires entries and stays within its size', async () => {
    let clock = 0;
    const store = new ConversationStore({ ttlMs: 1000, maxBytes: 40_000, now: () => clock });
    const { read, calls } = pages(Array.from({ length: 50 }, (_, index) => message(index)));
    const [a, b] = await Promise.all([store.whole('p\0T-1', read), store.whole('p\0T-1', read)]);
    assert.equal(a, b);
    assert.equal(calls.length, 1);
    await store.whole('p\0T-1', read);
    assert.equal(calls.length, 1, 'a fresh entry is served from memory');
    clock = 1000;
    await store.whole('p\0T-1', read);
    assert.equal(calls.length, 2, 'an expired entry is read again');
    const big = pages(Array.from({ length: 150 }, (_, index) => message(index)));
    await store.whole('p\0T-2', big.read);
    assert.ok(store.bytes <= 40_000);
    assert.ok(!store.entries.has('p\0T-1'), 'the least recently used entry made room');
});

test('a failed read is not kept and reads run one at a time', async () => {
    const store = new ConversationStore();
    let running = 0;
    let most = 0;
    const slow = async () => { running++; most = Math.max(most, running); await new Promise((resolve) => setTimeout(resolve, 5)); running--; return pagedConversation([message(0)])({ offset: 0, limit: 1000 }); };
    await Promise.all(['a', 'b', 'c'].map((key) => store.whole(key, slow)));
    assert.equal(most, 1);
    await assert.rejects(store.whole('bad', async () => { throw new Error('factory sessions failed'); }), /factory sessions failed/);
    assert.ok(!store.entries.has('bad') && !store.pending.has('bad'));
});

test('an urgent read goes ahead of queued reads, also when it was queued before', async () => {
    const store = new ConversationStore();
    const order = [];
    let release;
    const gate = new Promise((resolve) => { release = resolve; });
    const reader = (key, wait) => async () => { order.push(key); if (wait) await wait; return pagedConversation([message(0)])({ offset: 0, limit: 1000 }); };
    const reads = [store.whole('a', reader('a', gate)), store.whole('b', reader('b')), store.whole('c', reader('c')), store.whole('d', reader('d'))];
    reads.push(store.whole('link', reader('link'), { urgent: true }), store.whole('c', reader('c-again'), { urgent: true }));
    release();
    await Promise.all(reads);
    assert.deepEqual(order, ['a', 'c', 'link', 'b', 'd'], 'the link and the promoted read run first; c is read once');
});

test('a page cut from a whole read has the factory sessions shape', async () => {
    const whole = await readWholeConversation(pages(Array.from({ length: 120 }, (_, index) => message(index))).read);
    const page = pageOf(whole, 100, 50);
    assert.deepEqual(page.paging, { offset: 100, limit: 50, returned: 20, total: 120, nextOffset: null });
    assert.equal(page.messages[0].anchor, 'c1:0:101');
    assert.equal(page.indexed, true, 'the index fields come with it');
    assert.equal(pageFits(whole, 100, 50), true);
    assert.equal(pageFits(whole, 120, 50), false, 'a page at the end is read live, for new messages');
    const cut = await readWholeConversation(pages(Array.from({ length: 2500 }, (_, index) => message(index))).read, { maxMessages: 1000 });
    assert.equal(pageFits(cut, 950, 50), true);
    assert.equal(pageFits(cut, 980, 50), false, 'a truncated read serves only pages it holds');
    assert.deepEqual(pageOf(cut, 950, 50).paging, { offset: 950, limit: 50, returned: 50, total: 2500, nextOffset: 1000 });
});

test('matches carry positions; a result gets its snippet only when described', () => {
    const list = [message(0, { text: '', tools: [{ name: 'Read', input: 'a.txt', outputLength: 1 }, { name: 'Bash', input: 'echo Needle', outputLength: 1 }] }), message(1)];
    assert.deepEqual(findMatches(list, 'needle'), [{ index: 0, field: 'tool', tool: 1, at: 10 }]);
    assert.equal(describeMatch(list, findMatches(list, 'needle')[0], 'needle').snippet, 'Bash echo Needle');
});

test('the conversation store and the read model never write files', () => {
    for (const name of ['conversation-store.js', 'read-model.js']) {
        const source = fs.readFileSync(new URL(`../server/${name}`, import.meta.url), 'utf8');
        assert.doesNotMatch(source, /from 'node:fs'|require\(|writeFile|createWriteStream/, name);
    }
});
