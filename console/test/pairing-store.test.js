import assert from 'node:assert/strict';
import test from 'node:test';
import { forgetRefused, readStored, STORED, writeStored } from '../ui/src/pairing-store.js';

// A localStorage stand-in shared by two "tabs".
function memoryStorage() {
    const values = new Map();
    return {
        getItem: (key) => (values.has(key) ? values.get(key) : null),
        setItem: (key, value) => values.set(key, String(value)),
        removeItem: (key) => values.delete(key),
        values,
    };
}

const OLD = { token: 'a'.repeat(64), instanceId: 'run1' };
const NEW = { token: 'b'.repeat(64), instanceId: 'run1' };

test('a refused token is forgotten while the storage still holds it', () => {
    const storage = memoryStorage();
    writeStored(storage, OLD);
    assert.equal(forgetRefused(storage, OLD.token), null);
    assert.equal(storage.values.has(STORED), false);
});

test('a newer pairing stored by another tab survives the refusal of the older token', () => {
    const storage = memoryStorage();
    writeStored(storage, OLD);
    // Another tab pairs again while this tab's write with OLD is refused.
    writeStored(storage, NEW);
    assert.deepEqual(forgetRefused(storage, OLD.token), NEW);
    assert.deepEqual(readStored(storage), NEW, 'the newer token is still stored');
    assert.equal(forgetRefused(storage, NEW.token), null, 'it goes once it is refused itself');
    assert.equal(readStored(storage), null);
});

test('no stored pairing, malformed values and a refused storage read as unpaired', () => {
    const storage = memoryStorage();
    assert.equal(forgetRefused(storage, OLD.token), null);
    storage.setItem(STORED, '{"token":42}');
    assert.equal(readStored(storage), null);
    storage.setItem(STORED, 'not json');
    assert.equal(readStored(storage), null);
    const refusing = { getItem() { throw new Error('SecurityError'); }, setItem() { throw new Error('SecurityError'); }, removeItem() { throw new Error('SecurityError'); } };
    assert.equal(readStored(refusing), null);
    assert.doesNotThrow(() => writeStored(refusing, OLD));
    assert.equal(forgetRefused(refusing, OLD.token), null);
    assert.equal(readStored(null), null, 'no storage at all');
});
