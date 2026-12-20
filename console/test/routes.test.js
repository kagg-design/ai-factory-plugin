import assert from 'node:assert/strict';
import test from 'node:test';
import { buildTable, matchRoute, paths } from '../ui/src/routes.js';

const table = buildTable([
    { name: 'factory', pattern: '/factory/:projectId' },
    { name: 'overview', pattern: '/' },
    { name: 'conversation', pattern: '/factory/:projectId/task/:taskId/conversation' },
    { name: 'inbox', pattern: '/inbox' },
    { name: 'metrics', pattern: '/metrics' },
    { name: 'metrics-factory', pattern: '/metrics/:projectId' },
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
