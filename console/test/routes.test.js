import assert from 'node:assert/strict';
import test from 'node:test';
import { backHref, buildTable, conversationRoute, matchRoute, paths, safeFrom, screenKey } from '../ui/src/routes.js';

const table = buildTable([
    { name: 'factory', pattern: '/factory/:projectId' },
    { name: 'overview', pattern: '/' },
    { name: 'conversation', pattern: '/factory/:projectId/task/:taskId/conversation' },
    { name: 'inbox', pattern: '/inbox' },
    { name: 'metrics', pattern: '/metrics' },
    { name: 'metrics-factory', pattern: '/metrics/:projectId' },
    { name: 'pair', pattern: '/pair' },
]);
const match = (hash) => {
    const found = matchRoute(table, hash);
    return found && { name: found.route.name, params: found.params, query: found.query };
};

test('the overview and factory routes keep their hashes', () => {
    assert.deepEqual(match(''), { name: 'overview', params: {}, query: {} });
    assert.deepEqual(match('#/'), { name: 'overview', params: {}, query: {} });
    assert.deepEqual(match('#/factory/example-0a1b2c3d'), { name: 'factory', params: { projectId: 'example-0a1b2c3d' }, query: {} });
    assert.deepEqual(match(paths.factory('a b')), { name: 'factory', params: { projectId: 'a b' }, query: {} });
});

test('screens of other tasks register without taking each other\'s hashes', () => {
    assert.deepEqual(match(paths.conversation('example-0a1b2c3d', 'T-42')),
        { name: 'conversation', params: { projectId: 'example-0a1b2c3d', taskId: 'T-42' }, query: {} });
    assert.equal(paths.inbox('example-0a1b2c3d', 'T-42'), '#/inbox?task=example-0a1b2c3d/T-42');
    assert.deepEqual(match(paths.inbox('example-0a1b2c3d', 'T-42')), { name: 'inbox', params: {}, query: { task: 'example-0a1b2c3d/T-42' } });
    assert.deepEqual(match(paths.metrics()), { name: 'metrics', params: {}, query: {} });
    assert.equal(paths.inbox(), '#/inbox');
    assert.equal(paths.pair(), '#/pair');
    assert.deepEqual(match(paths.pair()), { name: 'pair', params: {}, query: {} });
    assert.deepEqual(match(paths.metrics('a b')), { name: 'metrics-factory', params: { projectId: 'a b' }, query: {} });
    assert.equal(match('#/factory/example/task/T-42'), null, 'a partial path is no screen');
    assert.equal(match('#/factory/%E0%A4%A'), null, 'a malformed escape is no screen');
    assert.equal(match('#/nowhere'), null);
    assert.throws(() => buildTable([{ name: 'a', pattern: '/inbox' }, { name: 'b', pattern: '/inbox' }]), /Two screens/);
    assert.throws(() => buildTable([{ name: 'a', pattern: '/factory/:a' }, { name: 'b', pattern: '/factory/:b' }]),
        /Two screens register the route '\/factory\/:b' \(also '\/factory\/:a'\)/, 'parameter names do not make another route');
    assert.doesNotThrow(() => buildTable([{ name: 'a', pattern: '/factory/:a' }, { name: 'b', pattern: '/factory/new' }]), 'a literal is another route');
    assert.throws(() => buildTable([{ name: 'a', pattern: 'inbox' }]), /pattern/);
});

test("'from' is accepted only as an in-app '#/' route", () => {
    for (const value of ['#/', '#/inbox', '#/inbox?question=q1&task=T-42', '#/factory/example-0a1b2c3d']) assert.equal(safeFrom(value), value, value);
    for (const value of [null, undefined, '', 'https://example.invalid/', 'http:#/x', '//example.invalid', '#//example.invalid', '#/a//b',
        '/#/inbox', 'inbox', '#inbox', 'javascript:alert(1)', '#/x\\y', ' #/inbox', '#/in box', '#/x\ny', '#/x\ty', `#/${'a'.repeat(2000)}`, 42]) {
        assert.equal(safeFrom(value), null, JSON.stringify(value));
    }
});

const opened = (hash) => {
    const found = matchRoute(table, hash);
    return found?.route.name === 'conversation' ? conversationRoute(found.params, found.query) : null;
};

test('a conversation route keeps its anchor and only a safe back link', () => {
    const hash = paths.conversation('example-0a1b2c3d', 'T-42', { anchor: 'c1:0:2', from: '#/inbox?question=q1' });
    assert.equal(hash, '#/factory/example-0a1b2c3d/task/T-42/conversation?anchor=c1%3A0%3A2&from=%23%2Finbox%3Fquestion%3Dq1');
    assert.deepEqual(opened(hash), { projectId: 'example-0a1b2c3d', taskId: 'T-42', anchor: 'c1:0:2', session: null, at: null, from: '#/inbox?question=q1' });
    assert.equal(backHref(opened(hash)), '#/inbox?question=q1');
    for (const from of ['https://example.invalid/', '//example.invalid', '#//example.invalid', 'x']) {
        const route = opened(`#/factory/example-0a1b2c3d/task/T-42/conversation?from=${encodeURIComponent(from)}`);
        assert.equal(route.from, null, from);
        assert.equal(backHref(route), '#/factory/example-0a1b2c3d', 'falls back to the factory screen');
    }
    assert.equal(paths.conversation('p', 'T-1', { from: 'https://example.invalid/' }), '#/factory/p/task/T-1/conversation', 'an unsafe from is never written');
});

test('an event link opens at its session and time', () => {
    const hash = paths.conversation('p', 'T-1', { session: 'c1', at: '2026-12-01T10:00:00Z', from: paths.factory('p') });
    assert.deepEqual(opened(hash), { projectId: 'p', taskId: 'T-1', anchor: null, session: 'c1', at: '2026-12-01T10:00:00Z', from: '#/factory/p' });
    for (const hash of ['#/factory/p/task/T-1', '#/factory/p/task/T-1/other']) assert.equal(opened(hash), null, hash);
});

test('another screen or parameter is a new screen, a query change is not', () => {
    const key = (hash) => screenKey(matchRoute(table, hash));
    assert.notEqual(key('#/'), key('#/factory/p'));
    assert.notEqual(key('#/factory/p'), key('#/factory/q'));
    assert.equal(key(paths.conversation('p', 'T-1')), key(paths.conversation('p', 'T-1', { anchor: 'c1:0:2' })));
    assert.equal(screenKey(null), screenKey(null), 'an unknown route has a key too');
});
