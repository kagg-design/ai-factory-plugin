import assert from 'node:assert/strict';
import test from 'node:test';
import { CliError, createCliSources } from '../server/sources.js';
import { fakeSources, fixture, pageHeaders, pairBrowser, rawRequest, startConsole } from './helpers.js';

// Removing an old factory record from the overview: only a paired page on this
// computer, only an old record, only the folder the page showed, and only
// through `factory purge record`, which checks for live processes itself.
const FOLDER = 'C:\\FactoryRuntime\\projects\\old-55667788';
const json = { 'Content-Type': 'application/json' };
const removals = (sources) => sources.calls.filter(([name]) => name === 'remove-record').map(([, args]) => args.projectId);
const removalArgs = (sources) => sources.calls.filter(([name]) => name === 'remove-record').map(([, args]) => args);

async function withConsole(options, body) {
    const consoleApp = await startConsole(options);
    try { await body(consoleApp); } finally { await consoleApp.close(); }
}
const remove = (port, projectId, folder, headers, extra = {}) => rawRequest(port, { path: `/api/factories/${projectId}/remove-record`, method: 'POST', headers: { ...headers, ...json }, body: JSON.stringify({ folder, ...extra }) });

test('an unpaired page or a script removes nothing', () => withConsole({}, async ({ port, sources }) => {
    const unpaired = await remove(port, 'old-55667788', FOLDER, pageHeaders(port));
    assert.equal(unpaired.status, 401, unpaired.text);
    const { cookie, token } = await pairBrowser(port);
    const script = await remove(port, 'old-55667788', FOLDER, { Cookie: cookie, 'X-Console-Write-Token': token });
    assert.equal(script.status, 403, 'a client without the page Origin is refused');
    assert.deepEqual(removals(sources), []);
}));

test('a paired page removes exactly the old record whose folder it showed', () => withConsole({}, async ({ port, sources }) => {
    const { headers } = await pairBrowser(port);
    const live = await remove(port, 'example-0a1b2c3d', 'C:\\FactoryRuntime\\projects\\example-0a1b2c3d', headers);
    assert.equal(live.status, 409, live.text);
    assert.equal(live.body.error.kind, 'not-orphaned');
    const unknown = await remove(port, 'nope-00000000', FOLDER, headers);
    assert.equal(unknown.status, 404);
    const other = await remove(port, 'old-55667788', 'C:\\FactoryRuntime\\projects', headers);
    assert.equal(other.status, 409, other.text);
    assert.deepEqual([other.body.error.kind, other.body.error.folder], ['changed', FOLDER]);
    const extra = await rawRequest(port, { path: '/api/factories/old-55667788/remove-record', method: 'POST', headers: { ...headers, ...json }, body: JSON.stringify({ folder: FOLDER, all: true }) });
    assert.equal(extra.status, 400);
    assert.deepEqual(removals(sources), [], 'nothing ran for a refused request');
    const removed = await remove(port, 'old-55667788', FOLDER, headers);
    assert.equal(removed.status, 200, removed.text);
    assert.equal(removed.body.result.removed, true);
    assert.deepEqual(removalArgs(sources), [{ projectId: 'old-55667788', folders: [FOLDER], allCopies: false, force: false, includePluginRuntime: false }]);
    assert.ok(sources.calls.filter(([name]) => name === 'status').length >= 2, 'the status is read again before and after');
}));

// The status of a record that has a copy of its ID in the plugin checkout's
// legacy home. The record itself is old; the copy was written yesterday.
const LEGACY = 'C:\\src\\plugin\\runtime\\projects\\OLD-55667788';
function shadowedStatus({ recentCopy = true } = {}) {
    const status = fixture('status-v1.json');
    const yesterday = new Date(Date.now() - 24 * 60 * 60 * 1000).toISOString();
    status.machine.pluginRuntimeHomes = ['C:\\src\\plugin\\runtime'];
    status.machine.shadowedProjects = [{ projectId: 'OLD-55667788', runtimeHome: 'C:\\src\\plugin\\runtime', shadowedBy: 'C:\\FactoryRuntime', orphanReason: 'repository-missing', stateWrittenAt: recentCopy ? yesterday : '2026-01-01T00:00:00Z' }];
    const old = status.projects.find((entry) => entry.projectId === 'old-55667788');
    old.orphanReason = 'repository-missing';
    old.freshness.stateWrittenAt = '2026-01-01T00:00:00Z';
    return status;
}

test('a record with copies goes only with every copy shown, a recent copy only with the warning, a plugin checkout copy only named', () => withConsole({ sources: fakeSources({ status: shadowedStatus() }) }, async ({ port, sources }) => {
    const { headers } = await pairBrowser(port);
    const copies = [FOLDER, LEGACY];
    const one = await remove(port, 'old-55667788', FOLDER, headers, { force: true, pluginRuntimeFolders: [LEGACY] });
    assert.equal(one.status, 409, one.text);
    assert.deepEqual([one.body.error.kind, one.body.error.copies], ['changed', copies], 'the page must show the legacy copy too');
    const unconfirmed = await remove(port, 'old-55667788', FOLDER, headers, { copies, pluginRuntimeFolders: [LEGACY] });
    assert.equal(unconfirmed.status, 409, unconfirmed.text);
    assert.deepEqual([unconfirmed.body.error.kind, unconfirmed.body.error.recent], ['recent', [LEGACY]], 'a recent copy needs -Force though the record itself is old');
    assert.match(unconfirmed.body.error.message, /within 7 days \(C:\\src\\plugin\\runtime\\projects\\OLD-55667788 at .*\), so it may still be a live factory/);
    const unnamed = await remove(port, 'old-55667788', FOLDER, headers, { copies, force: true });
    assert.equal(unnamed.status, 409, unnamed.text);
    assert.deepEqual([unnamed.body.error.kind, unnamed.body.error.pluginRuntimeFolders], ['plugin-runtime', [LEGACY]]);
    const wrongName = await remove(port, 'old-55667788', FOLDER, headers, { copies, force: true, pluginRuntimeFolders: [FOLDER] });
    assert.equal(wrongName.body.error?.kind, 'plugin-runtime', wrongName.text);
    for (const bad of [{ force: 'yes' }, { pluginRuntimeFolders: LEGACY }, { pluginRuntimeFolders: [1] }]) {
        const wrongType = await remove(port, 'old-55667788', FOLDER, headers, { copies, ...bad });
        assert.equal(wrongType.status, 400, JSON.stringify(bad));
    }
    assert.deepEqual(removals(sources), []);
    const removed = await remove(port, 'old-55667788', FOLDER, headers, { copies, force: true, pluginRuntimeFolders: [LEGACY] });
    assert.equal(removed.status, 200, removed.text);
    assert.deepEqual(removalArgs(sources), [{ projectId: 'old-55667788', folders: copies, allCopies: true, force: true, includePluginRuntime: true }]);
}));

test('an old copy needs no -Force, and only a plugin checkout copy needs naming', () => withConsole({ sources: fakeSources({ status: shadowedStatus({ recentCopy: false }) }) }, async ({ port, sources }) => {
    const { headers } = await pairBrowser(port);
    const removed = await remove(port, 'old-55667788', FOLDER, headers, { copies: [FOLDER, LEGACY], pluginRuntimeFolders: [LEGACY] });
    assert.equal(removed.status, 200, removed.text);
    assert.deepEqual(removalArgs(sources), [{ projectId: 'old-55667788', folders: [FOLDER, LEGACY], allCopies: true, force: false, includePluginRuntime: true }]);
}));

test('a record still recorded as active is never removed from the console', async () => {
    const status = shadowedStatus({ recentCopy: false });
    status.machine.shadowedProjects[0].recordedActive = true;
    await withConsole({ sources: fakeSources({ status }) }, async ({ port, sources }) => {
        const { headers } = await pairBrowser(port);
        const refused = await remove(port, 'old-55667788', FOLDER, headers, { copies: [FOLDER, LEGACY], force: true, pluginRuntimeFolders: [LEGACY] });
        assert.equal(refused.status, 409, refused.text);
        assert.equal(refused.body.error.kind, 'recorded-active');
        assert.match(refused.body.error.message, /remove it from PowerShell/);
        assert.deepEqual(removals(sources), []);
    });
});

test("the factory command's refusal, such as a live process, is shown and nothing else runs", async () => {
    const refusal = new CliError('factory purge record', { code: 1, stdout: '', stderr: "Refusing 'old-55667788': it has live processes: the scheduler (PID 42). Stop them first.\n" });
    const sources = fakeSources({ removeRecord: () => { throw refusal; } });
    await withConsole({ sources }, async ({ port }) => {
        const { headers } = await pairBrowser(port);
        const refused = await remove(port, 'old-55667788', FOLDER, headers);
        assert.equal(refused.status, 409, refused.text);
        assert.equal(refused.body.error.kind, 'cli');
        assert.match(refused.body.error.message, /has live processes: the scheduler \(PID 42\)/);
    });
});

test('the removal runs factory purge record with every confirmed folder, -Yes and --json from the home folder', async () => {
    const runs = [];
    const run = async (command, args, options) => { runs.push({ args: args.slice(args.indexOf('-File') + 2), options }); return { code: 0, stdout: '{"removed":true}', stderr: '' }; };
    const sources = createCliSources({ pluginRoot: 'C:\\plugin', pwsh: 'pwsh.exe', run, bridge: { request: async () => ({}), stop() {} } });
    assert.deepEqual(await sources.removeRecord({ projectId: 'old-55667788', folders: [FOLDER] }), { removed: true });
    assert.deepEqual(runs[0].args, ['purge', 'record', 'old-55667788', '-ExpectedFolder', FOLDER, '-Yes', '--json']);
    await sources.removeRecord({ projectId: 'old-55667788', folders: [FOLDER, LEGACY], allCopies: true, force: true, includePluginRuntime: true });
    assert.deepEqual(runs[1].args, ['purge', 'record', 'old-55667788', '-ExpectedFolder', FOLDER, '-ExpectedFolder', LEGACY, '-AllCopies', '-Force', '-IncludePluginRuntime', '-Yes', '--json']);
    assert.equal(runs[0].options.killOnTimeout, false, 'a removal is never killed half way');
    await assert.rejects(sources.removeRecord({ projectId: '-Force', folders: [FOLDER] }), /Refusing project ID/);
    await assert.rejects(sources.removeRecord({ projectId: '..\\x', folders: [FOLDER] }), /Refusing project ID/);
    await assert.rejects(sources.removeRecord({ projectId: 'old-55667788', folders: ['projects\\old-55667788'] }), /Refusing folder/);
    await assert.rejects(sources.removeRecord({ projectId: 'old-55667788', folders: [FOLDER, 'C:\\x\r\n-Force'] }), /Refusing folder/);
    await assert.rejects(sources.removeRecord({ projectId: 'old-55667788', folders: [] }), /without a confirmed folder/);
    assert.equal(runs.length, 2);
});
