import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { createLaunchers } from '../server/launchers.js';
import { createCliSources } from '../server/sources.js';
import { fakeSources, pairBrowser, rawRequest, startConsole } from './helpers.js';

const id = 'example-0a1b2c3d';
const uri = '/api/factories/' + id + '/launch';
const link = 'https://claude.ai/code/session_A12';

function fixture(t) {
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'console-favorites-'));
    t.after(() => fs.rmSync(directory, { recursive: true, force: true }));
    const projects = [{ projectId: id, ok: true, repositoryPath: 'C:\\my app', paused: true }];
    const calls = [];
    const readModel = { getStatus: async () => ({ document: { projects } }), refreshStatus: async () => {} };
    const sources = { launch: async (action, key) => {
        calls.push([action, key]);
        if (action === 'list') return { projects: [{ projectId: id, canChat: true, url: link, process: 'stopped' }] };
        if (action === 'chat') return { state: 'link', url: link };
        return { state: action === 'start' ? 'started' : 'starting' };
    } };
    const create = () => createLaunchers({ sources, readModel, directory });
    return { create, projects, sources, calls, launchers: create() };
}

test('launch POST needs pairing, rejects extra arguments, and public status omits the bridge URL', async (t) => {
    const { launchers, calls, projects } = fixture(t);
    const server = await startConsole({ sources: fakeSources(), appOptions: { launchers } });
    t.after(() => server.close());
    const post = (body, headers) => rawRequest(server.port, { path: uri, method: 'POST', headers: { ...headers, 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
    assert.equal((await post({ action: 'start' })).status, 403);
    const { headers } = await pairBrowser(server.port);
    assert.equal((await post({ action: 'start', repository: 'C:\\other' }, headers)).status, 400);
    assert.equal((await post({ action: 'resume' }, headers)).status, 400);
    assert.equal((await post({ action: 'chat' }, { ...headers, 'X-Console-Write-Token': 'no' })).status, 403);
    assert.deepEqual(calls, []);
    const overview = await rawRequest(server.port, { path: '/api/launchers' });
    assert.equal(overview.status, 200);
    assert.equal(overview.text.includes(link), false);
    assert.equal((await post({ action: 'start' }, headers)).body.state, 'started');
    projects[0].orphaned = true;
    assert.equal((await post({ action: 'start' }, headers)).status, 409);
    assert.deepEqual(calls, [['list', undefined], ['start', id]]);
});

test('a favorite can be saved before discovery finishes without resetting sign-in on an existing favorite', async (t) => {
    const { launchers, sources } = fixture(t);
    let finish;
    sources.launch = () => new Promise((resolve) => { finish = resolve; });
    const reading = launchers.overview();
    const change = async (action) => (await launchers.perform(id, { action }, true)).body;
    assert.deepEqual(await change('favorite'), { favorite: true, automatic: false });
    assert.deepEqual(await change('automatic'), { favorite: true, automatic: true });
    assert.deepEqual(await change('favorite'), { favorite: true, automatic: true });
    finish({ projects: [{ projectId: id }] });
    const [row] = (await reading).projects;
    assert.equal(row.favorite, true);
    assert.equal(row.automatic, true);
});

const controls = { start: 'started', stop: 'stopped', terminal: 'starting', 'provider-start': 'provider-ready',
    'provider-stop': 'provider-stopped', 'scheduler-start': 'scheduler-start', 'scheduler-stop': 'scheduler-stop', 'scheduler-restart': 'scheduler-restart' };

test('desktop controls cannot substitute a terminal for background start or relay raw process details', async (t) => {
    const { launchers, sources } = fixture(t);
    for (const [action, state] of Object.entries(controls)) {
        sources.launch = async (op, key) => {
            assert.equal(op, action);
            assert.equal(key, id);
            return { state, pid: 123, url: link };
        };
        assert.deepEqual(await launchers.perform(id, { action }, true), { status: 200, body: { state } });
        assert.equal((await launchers.perform(id, { action, pid: 123 }, true)).status, 400);
    }
    sources.launch = async () => ({ state: 'starting' });
    assert.equal((await launchers.perform(id, { action: 'start' }, true)).status, 409);
});

test('phone can only request a verified chat, never a terminal or a sign-in change', async (t) => {
    const { launchers, calls, sources } = fixture(t);
    for (const action of [...Object.keys(controls),'automatic','manual','favorite','unfavorite']) {
        assert.equal((await launchers.perform(id, { action }, false)).status, 403);
    }
    assert.equal((await launchers.perform(id, { action: 'chat' }, false)).body.url, link);
    assert.deepEqual(calls, [['chat', id]]);
    sources.launch = async () => ({ state: 'link', url: link + '?redirect=wrong' });
    assert.equal((await launchers.perform(id, { action: 'chat' }, false)).status, 409);
});

test('sign-in runs only opted-in favorites across restarts, removal cancels automatic start', async (t) => {
    const { launchers, create, calls } = fixture(t);
    const change = (action) => launchers.perform(id, { action }, true);
    assert.equal((await change('automatic')).status, 409);
    assert.equal((await change('favorite')).body.automatic, false);
    await create().startFavorites(true);
    assert.deepEqual(calls, []);
    await create().startFavorites(false);
    await change('automatic');
    await create().startFavorites(true);
    await change('unfavorite');
    await create().startFavorites(false);
    assert.deepEqual(calls, [['start', id], ['start', id]]);
});

test('simultaneous launch and chat requests cannot open two copies', async (t) => {
    const { launchers } = fixture(t);
    const first = launchers.perform(id, { action: 'start' }, true);
    assert.equal((await launchers.perform(id, { action: 'chat' }, false)).status, 409);
    assert.equal((await first).status, 200);
});

test('pwsh receives fixed actions and a single ID argument', async () => {
    const calls = [];
    const sources = createCliSources({ pluginRoot: 'C:\\factory', run: async (cmd, args) => {
        calls.push(args);
        return { code: 0, stdout: '{}', stderr: '' };
    } });
    await sources.launch('start', id);
    assert.deepEqual(calls[0].slice(-3), ['-Action', 'start', '-ProjectId:' + id]);
    await assert.rejects(sources.launch('start', '-File'));
    for (const action of Object.keys(controls)) {
        await sources.launch(action, id);
        assert.deepEqual(calls.at(-1).slice(-3), ['-Action', action, '-ProjectId:' + id]);
    }
    await assert.rejects(sources.launch('stop-all', id));
    assert.equal(calls.length, 1 + Object.keys(controls).length);
});
