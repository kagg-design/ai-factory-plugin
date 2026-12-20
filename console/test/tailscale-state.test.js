import assert from 'node:assert/strict';
import test from 'node:test';
import { analyzeServeConfig, createServeMonitor, parseSelfStatus, parseServicePid, serveBlockReason, targetsPort } from '../server/tailscale-state.js';

const HOST = 'laptop.tail1234.ts.net';
const PORT = 47800;
const web = (proxy, hostPort = `${HOST}:443`) => ({ [hostPort]: { Handlers: { '/': { Proxy: proxy } } } });
const SERVED = { TCP: { 443: { HTTPS: true } }, Web: web(`http://127.0.0.1:${PORT}/secret`) };
const SELF = { BackendState: 'Running', Self: { DNSName: `${HOST}.`, TailscaleIPs: ['100.101.102.103', 'fd7a:115c:a1e0::1'] } };
const SERVICE = 'SERVICE_NAME: Tailscale\r\n        TYPE               : 10  WIN32_OWN_PROCESS\r\n        STATE              : 4  RUNNING\r\n        PID                : 4321\r\n';

test('the serve configuration names whether the console is served, forwarded or funneled', () => {
    assert.deepEqual(analyzeServeConfig(SERVED, PORT), { serving: true, tcpForward: false, funnel: false });
    assert.deepEqual(analyzeServeConfig({}, PORT), { serving: false, tcpForward: false, funnel: false });
    assert.equal(analyzeServeConfig({ ...SERVED, AllowFunnel: { [`${HOST.toUpperCase()}:443`]: true } }, PORT).funnel, true);
    assert.equal(analyzeServeConfig({ ...SERVED, AllowFunnel: { [`${HOST}:8443`]: true } }, PORT).funnel, false, 'Funnel on another port');
    assert.equal(analyzeServeConfig({ ...SERVED, AllowFunnel: { [`${HOST}:443`]: false } }, PORT).funnel, false);
    const foreground = { Foreground: { session1: { Web: web(`127.0.0.1:${PORT}`, `${HOST}:8443`), AllowFunnel: { [`${HOST}:8443`]: true } } } };
    assert.equal(analyzeServeConfig(foreground, PORT).funnel, true, 'a foreground session is read too');
    const service = { Services: { 'svc:console': { Web: web(`http://localhost:${PORT}`, 'console.tail1234.ts.net:443') } } };
    assert.equal(analyzeServeConfig(service, PORT).serving, true);
    const tcp = { TCP: { 10000: { TCPForward: `127.0.0.1:${PORT}` } }, AllowFunnel: { [`${HOST}:10000`]: true } };
    assert.deepEqual(analyzeServeConfig(tcp, PORT), { serving: false, tcpForward: true, funnel: true });
    assert.equal(analyzeServeConfig({ Web: web('http://127.0.0.1:3000') }, PORT).serving, false, 'another backend');
});

test('an unknown serve configuration shape is an error, never a guess', () => {
    for (const config of [null, [], 'x', { Web: [] }, { Web: { [`${HOST}:443`]: 1 } }, { AllowFunnel: true }, { Foreground: { a: 1 } }]) {
        assert.throws(() => analyzeServeConfig(config, PORT), /serve configuration/, JSON.stringify(config));
    }
});

test('targets on other ports and hosts are told apart', () => {
    assert.equal(targetsPort(`http://127.0.0.1:${PORT}/x`, PORT), true);
    assert.equal(targetsPort(String(PORT), PORT), true);
    assert.equal(targetsPort(`http://[::1]:${PORT}`, PORT), true);
    assert.equal(targetsPort(`http://127.0.0.1:${PORT}1`, PORT), false);
    assert.equal(targetsPort('http://127.0.0.1', PORT), false);
    assert.equal(targetsPort(undefined, PORT), false);
});

test('status and service output are parsed strictly', () => {
    assert.deepEqual(parseSelfStatus(SELF), { running: true, dnsName: HOST, selfAddresses: ['100.101.102.103', 'fd7a:115c:a1e0::1'] });
    assert.throws(() => parseSelfStatus({ Self: { TailscaleIPs: [] } }), /no address/);
    assert.throws(() => parseSelfStatus({}), /no Self/);
    assert.equal(parseServicePid(SERVICE), 4321);
    assert.equal(parseServicePid(SERVICE.replace('4  RUNNING', '1  STOPPED')), null);
    assert.equal(parseServicePid('[SC] EnumQueryServicesStatus:OpenService FAILED 1060'), null);
});

function fakeRun(outputs) {
    const calls = [];
    const run = async (file, args) => {
        calls.push([file, ...args].join(' '));
        const key = file === 'sc' ? 'service' : args[0];
        const value = outputs[key];
        if (value instanceof Error) throw value;
        return typeof value === 'string' ? value : JSON.stringify(value);
    };
    return { run, calls };
}

test('the monitor reads serve, self and service state together, and fails closed', async () => {
    const outputs = { serve: SERVED, status: SELF, service: SERVICE };
    const { run, calls } = fakeRun(outputs);
    let clock = 1000;
    const logs = [];
    const monitor = createServeMonitor({ port: PORT, run, now: () => clock, maxAgeMs: 500, log: (line) => logs.push(line) });
    assert.equal(serveBlockReason(monitor.current(), HOST), 'serve-state-unknown', 'nothing read yet');
    const state = await monitor.refresh();
    assert.equal(state.servicePid, 4321);
    assert.equal(serveBlockReason(state, HOST), null);
    assert.equal(calls.length, 3);
    clock += 501;
    assert.equal(serveBlockReason(monitor.current(), HOST), 'serve-state-unknown', 'a stale state is unknown');

    outputs.serve = { ...SERVED, AllowFunnel: { [`${HOST}:443`]: true } };
    assert.equal(serveBlockReason(await monitor.refresh(), HOST), 'funnel');
    outputs.serve = '{ not json';
    assert.equal(serveBlockReason(await monitor.refresh(), HOST), 'serve-state-unknown');
    assert.equal(monitor.current().error, 'serve-config');
    outputs.serve = SERVED;
    outputs.service = SERVICE.replace('4  RUNNING', '1  STOPPED');
    assert.equal(serveBlockReason(await monitor.refresh(), HOST), 'serve-state-unknown');
    assert.equal(monitor.current().error, 'service-stopped');
    outputs.service = new Error('sc failed');
    assert.equal(serveBlockReason(await monitor.refresh(), HOST), 'serve-state-unknown');
    assert.equal(monitor.current().error, 'service-query');
    assert.ok(logs.length >= 2, 'unknown states are logged');
    assert.ok(logs.some((line) => line.includes('sc failed')), 'with the raw error text');
    outputs.service = SERVICE;
    outputs.status = new Error('spawn tools/tailscale.exe ENOENT');
    await monitor.refresh();
    assert.equal(monitor.current().error, 'tailscale-status', 'a fixed code, never the raw text');
    outputs.status = { BackendState: 'Running' };
    await monitor.refresh();
    assert.equal(monitor.current().error, 'self-status');
    outputs.status = SELF;
    outputs.service = SERVICE;
    outputs.serve = '';
    assert.equal(serveBlockReason(await monitor.refresh(), HOST), 'not-served');
    outputs.serve = SERVED;
    outputs.status = { ...SELF, Self: { ...SELF.Self, DNSName: 'other.tail1234.ts.net.' } };
    assert.equal(serveBlockReason(await monitor.refresh(), HOST), 'tailnet-host');
    outputs.status = { ...SELF, BackendState: 'Stopped' };
    assert.equal(serveBlockReason(await monitor.refresh(), HOST), 'tailscale-stopped');
});

test('concurrent refreshes share one read', async () => {
    const { run, calls } = fakeRun({ serve: SERVED, status: SELF, service: SERVICE });
    const monitor = createServeMonitor({ port: PORT, run });
    await Promise.all([monitor.refresh(), monitor.refresh(), monitor.refresh()]);
    assert.equal(calls.length, 3, 'three programs, once');
});
