import assert from 'node:assert/strict';
import test from 'node:test';
import { serialLoader } from '../ui/src/serial.js';

// A read the test finishes by hand, in any order.
function manualReads() {
    const pending = [];
    const read = (path) => new Promise((resolve, reject) => { pending.push({ path, resolve, reject }); });
    return { pending, read };
}
const settle = () => new Promise((resolve) => setImmediate(resolve));

test('a refresh during a read waits for it, so an older answer never lands last', async () => {
    const { pending, read } = manualReads();
    const delivered = [];
    const load = serialLoader(read, (path, result) => delivered.push([path, result]));
    const first = load('/api/a');
    load('/api/a');
    load('/api/a');
    assert.equal(pending.length, 1, 'one read at a time');
    pending[0].resolve('old');
    await settle();
    assert.equal(pending.length, 2, 'the changes that arrived meanwhile ask for one more read');
    pending[1].resolve('new');
    await first;
    assert.deepEqual(delivered, [['/api/a', { value: 'old' }], ['/api/a', { value: 'new' }]]);
    assert.equal(pending.length, 2, 'two refreshes during one read cost one more read, not two');
});

test('the next read follows the newest path, and a failed read is delivered as an error', async () => {
    const { pending, read } = manualReads();
    const delivered = [];
    const load = serialLoader(read, (path, result) => delivered.push([path, result]));
    const first = load('/api/a');
    load('/api/b');
    pending[0].reject(new Error('HTTP 503'));
    await settle();
    assert.equal(pending[1].path, '/api/b');
    pending[1].resolve('b');
    await first;
    assert.deepEqual(delivered, [['/api/a', { error: 'HTTP 503' }], ['/api/b', { value: 'b' }]]);
    await load(null);
    assert.equal(pending.length, 2, 'a null path reads nothing');
});
