import assert from 'node:assert/strict';
import test from 'node:test';
import { createConnectionProof, parseNetstatOwner, runProgram } from '../server/tailscale-proof.js';

const PORT = 47800;
const table = (rows) => ['', 'Active Connections', '', '  Proto  Local Address          Foreign Address        State           PID',
    ...rows.map(([local, remote, pid]) => `  TCP    ${local}        ${remote}        ESTABLISHED     ${pid}`)].join('\r\n');

test('netstat names the owner of the client end only when it is unique', () => {
    const text = table([[`127.0.0.1:52000`, `127.0.0.1:${PORT}`, 4321], [`127.0.0.1:${PORT}`, '127.0.0.1:52000', 999], ['127.0.0.1:52001', `127.0.0.1:${PORT}`, 77]]);
    assert.equal(parseNetstatOwner(text, 52000, PORT), 4321, 'the server end (PID 999) is not the owner');
    assert.equal(parseNetstatOwner(text, 52001, PORT), 77);
    assert.equal(parseNetstatOwner(text, 52002, PORT), null, 'not listed');
    assert.equal(parseNetstatOwner(table([['127.0.0.1:52000', `127.0.0.1:${PORT}1`, 4321]]), 52000, PORT), null, 'another port');
    assert.equal(parseNetstatOwner(`${text}\r\n${table([['127.0.0.1:52000', `127.0.0.1:${PORT}`, 5]])}`, 52000, PORT), null, 'two owners');
    assert.equal(parseNetstatOwner('garbage', 52000, PORT), null);
});

const service = (pid) => (pid === null ? 'SERVICE_NAME: Tailscale\r\n        STATE              : 1  STOPPED\r\n        PID                : 0\r\n'
    : `SERVICE_NAME: Tailscale\r\n        STATE              : 4  RUNNING\r\n        PID                : ${pid}\r\n`);

// `outputs` stands in for netstat (owner of port 52000; 52001 is always 4321)
// and `sc queryex Tailscale` (servicePid); `monitorPid` is what the monitor read.
function setup({ owner = 4321, servicePid = 4321, monitorPid = 4321, ok = true, platform = 'win32', fail = null, gate = null } = {}) {
    const outputs = { owner, servicePid };
    const calls = { netstat: 0, sc: 0, refresh: 0, running: 0, most: 0 };
    let clock = 0;
    const monitor = { current: () => ({ ok, servicePid: monitorPid }), refresh: () => { calls.refresh++; } };
    const run = async (file, args) => {
        calls[file]++;
        calls.running++;
        calls.most = Math.max(calls.most, calls.running);
        try {
            if (gate) await gate();
            if (fail === file) throw new Error(`${file} failed`);
            if (file === 'sc') {
                assert.deepEqual(args, ['queryex', 'Tailscale']);
                return service(outputs.servicePid);
            }
            assert.equal(file, 'netstat');
            return table([['127.0.0.1:52000', `127.0.0.1:${PORT}`, outputs.owner], ['127.0.0.1:52001', `127.0.0.1:${PORT}`, 4321]]);
        } finally { calls.running--; }
    };
    const proof = createConnectionProof({ port: PORT, monitor, run, platform, now: () => clock });
    return { proof, calls, outputs, tick: (ms) => { clock += ms; } };
}

test('a connection opened by the service process is proven once and cached', async () => {
    const { proof, calls } = setup();
    const socket = { remotePort: 52000 };
    proof.track(socket);
    assert.equal(await proof(socket), null);
    assert.equal(await proof(socket), null, 'a kept-alive connection');
    assert.deepEqual([calls.netstat, calls.sc], [1, 1], 'one lookup per connection, the service PID with it');
});

test('connections whose lookups overlap share one lookup', async () => {
    const { proof, calls } = setup();
    const first = { remotePort: 52000 };
    const second = { remotePort: 52001 };
    proof.track(first);
    proof.track(second);
    assert.deepEqual(await Promise.all([proof(first), proof(second)]), [null, null]);
    assert.deepEqual([calls.netstat, calls.sc], [1, 1]);
});

test('one lookup runs at a time: later connections wait for the next and share it', async () => {
    const waiting = [];
    const { proof, calls } = setup({ gate: () => new Promise((resolve) => waiting.push(resolve)) });
    const first = { remotePort: 52000 };
    proof.track(first);
    const results = [proof(first)];
    await new Promise((resolve) => setImmediate(resolve));
    // These connections arrive while the first lookup runs: it may predate them.
    for (let index = 0; index < 5; index++) {
        const socket = { remotePort: 52001 };
        proof.track(socket);
        results.push(proof(socket));
    }
    while (calls.netstat + calls.sc < 4) {
        waiting.splice(0).forEach((resolve) => resolve());
        await new Promise((resolve) => setImmediate(resolve));
    }
    waiting.splice(0).forEach((resolve) => resolve());
    assert.deepEqual(await Promise.all(results), [null, null, null, null, null, null]);
    assert.deepEqual([calls.netstat, calls.sc], [2, 2], 'two lookups for six connections');
    assert.equal(calls.most, 2, 'never more than one lookup (netstat and sc) at once');
});

test('a refusal is not cached: the same connection is looked up again', async () => {
    const { proof, calls, outputs } = setup({ owner: 999 });
    const socket = { remotePort: 52000 };
    proof.track(socket);
    assert.equal(await proof(socket), 'proxy-process');
    outputs.owner = 4321;
    assert.equal(await proof(socket), null, 'tailscaled restarted: the next request is proven again');
    assert.equal(await proof(socket), null);
    assert.equal(calls.netstat, 2, 'a success stays cached');
});

test('a connection from another process is refused (a forged request from a local process)', async () => {
    const { proof, calls } = setup({ owner: 999 });
    assert.equal(await proof({ remotePort: 52000 }), 'proxy-process');
    assert.equal(calls.refresh, 0);
});

test('a PID left over from a restarted tailscaled proves nothing', async () => {
    // The monitor still has 4321; tailscaled now runs as 5555, and another
    // process got 4321 and opened the connection.
    const { proof, calls, outputs, tick } = setup({ owner: 4321, servicePid: 5555 });
    assert.equal(await proof({ remotePort: 52000 }), 'proxy-process');
    assert.equal(calls.refresh, 1, 'the monitor reads the state again');
    outputs.owner = 5555;
    assert.equal(await proof({ remotePort: 52000 }), null, 'the new tailscaled is proven by the PID read with the connection');
    assert.equal(calls.refresh, 1, 'at most once per interval');
    tick(15_000);
    await proof({ remotePort: 52000 });
    assert.equal(calls.refresh, 2);
});

test('an unknown owner or state fails closed', async () => {
    assert.equal(await setup().proof({ remotePort: 52009 }), 'proxy-process', 'not listed');
    assert.equal(await setup({ fail: 'netstat' }).proof({ remotePort: 52000 }), 'proxy-process', 'netstat failed');
    assert.equal(await setup({ fail: 'sc' }).proof({ remotePort: 52000 }), 'proxy-process', 'sc failed');
    assert.equal(await setup({ ok: false }).proof({ remotePort: 52000 }), 'serve-state-unknown');
    assert.equal(await setup({ servicePid: null }).proof({ remotePort: 52000 }), 'proxy-process', 'the service is stopped');
    assert.equal(await setup({ platform: 'linux' }).proof({ remotePort: 52000 }), 'proxy-proof-unsupported');
    assert.equal(await setup().proof(null), 'proxy-process');
});

test('the Windows tools run from System32 by absolute path', { skip: process.platform !== 'win32' }, async () => {
    const text = await runProgram('netstat', ['-ano', '-p', 'TCP']);
    assert.match(text, /TCP/);
});
