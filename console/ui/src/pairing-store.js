// The write token a paired page keeps, with the console start it belongs to,
// in its origin's localStorage under STORED (docs/dev/CONSOLE.md, "Writes and
// pairing"). Every tab of the console shares it. `storage` is
// window.localStorage, or a stand-in in tests; a refused storage keeps the
// pairing only until a reload.

export const STORED = 'factory-console-pairing';

export function readStored(storage) {
    try {
        const value = JSON.parse(storage.getItem(STORED) ?? 'null');
        return typeof value?.token === 'string' && typeof value?.instanceId === 'string' ? value : null;
    } catch { return null; }
}

export function writeStored(storage, value) {
    try {
        if (value) storage.setItem(STORED, JSON.stringify(value));
        else storage.removeItem(STORED);
    } catch { /* storage refused */ }
}

// The console refused `refused`: the kept pairing is removed only while it
// still holds that token. A newer pairing that another tab stored meanwhile is
// kept and returned, so the caller checks it instead of unpairing.
export function forgetRefused(storage, refused) {
    const kept = readStored(storage);
    if (!kept || kept.token === refused) {
        if (kept) writeStored(storage, null);
        return null;
    }
    return kept;
}
