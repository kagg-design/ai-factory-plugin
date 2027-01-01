import assert from 'node:assert/strict';
import fs from 'node:fs';
import test from 'node:test';
import { PROBE_INTERVAL_MS, STATUS_CHANGE_MIN_MS } from '../server/config.js';
import * as server from '../server/contracts.js';
import { changesRunning, factoryNeedsLaunchers, factoryRunning, factorySubtitle, factoryTitle, isLocalPage, isOrphaned, isRecentRecord, isRecentWrite, launchConfirmation, oldRecord, orphanNotice, orphanReasonText, overview, pageTitle, pluginRuntimeConfirmation, recordedActiveNote, removalConfirmation, runState, runtimeFolder, SETTLE_MS, settlingAfter, startableFavorites, startStopButton, startStopControl, taskEntry } from '../ui/src/factories.js';
import { fixture } from './fixtures.js';

const STATUS = fixture('status-v1.json');
const project = (id) => structuredClone(STATUS.projects.find((entry) => entry.projectId === id));

test('a factory is named by its status title, with the folder name beside it when they differ', () => {
    assert.equal(factoryTitle(project('example-0a1b2c3d')), 'ExampleShop');
    assert.equal(factorySubtitle(project('example-0a1b2c3d')), 'example');
    assert.equal(factoryTitle(project('quiet-11223344')), 'quiet', 'an older status document without a title shows the name');
    assert.equal(factorySubtitle(project('quiet-11223344')), null);
    assert.equal(factorySubtitle({ title: 'Quiet', name: 'quiet' }), null, 'a title that only changes case adds nothing');
    assert.equal(factoryTitle({ projectId: 'bare-00000000', title: '', name: null }), 'bare-00000000');
});

test('the server and the interface agree on titles and old records; an unreadable entry is never one', () => {
    const entries = [...STATUS.projects, { projectId: 'x-00000000', ok: false, orphaned: true, orphanReason: 'repository-unknown' },
        { projectId: 'y-00000000', orphaned: true }, { projectId: 'z-00000000', title: '', name: 'zed' }, null];
    for (const entry of entries) {
        assert.equal(isOrphaned(entry), server.isOrphaned(entry), entry?.projectId);
        assert.equal(factoryTitle(entry), server.factoryTitle(entry), entry?.projectId);
    }
    assert.equal(isOrphaned(entries.at(-4)), false, 'ok: false stays a visible error');
    assert.equal(isOrphaned(project('old-55667788')), true);
});

test('the overview leaves out old factory records and counts only what it shows', () => {
    const { projects, hidden, hiddenRecords, machine } = overview(STATUS);
    assert.deepEqual(projects.map((entry) => entry.projectId), ['example-0a1b2c3d', 'broken-0badf00d', 'quiet-11223344'], 'running first, then by title');
    assert.equal(hidden, 1);
    // The line that says how many are left out opens a read-only list of them.
    // Each one says what it is, where it lives and how to remove it in a terminal.
    assert.deepEqual(hiddenRecords, [{ projectId: 'old-55667788', title: 'OldShop', orphanReason: 'repository-missing', repositoryPath: 'C:\\src\\old',
        runtimeHome: 'C:\\FactoryRuntime', folder: 'C:\\FactoryRuntime\\projects\\old-55667788', copies: ['C:\\FactoryRuntime\\projects\\old-55667788'],
        configRepo: 'old-shop', stateWrittenAt: '2026-11-08T10:00:00.0000000Z', recentlyWritten: false, recentCopies: [], pluginRuntimeFolders: [], recordedActive: false,
        preview: 'factory purge record old-55667788', command: 'factory purge record old-55667788 -Yes' }]);
    assert.equal(hiddenRecords[0].folder, server.projectDataPath(project('old-55667788')), 'the folder the page confirms is the one the service checks');
    assert.equal(orphanReasonText('repository-missing'), 'repository folder no longer exists');
    assert.equal(orphanReasonText('repository-unknown'), 'repository cannot be determined');
    assert.deepEqual(machine, { projectCount: 3, runningCount: 1, activeWorkers: 2, operatorItems: 1 }, "the old record's GO item is not waiting on the operator");
    // A stopped scheduler, an unknown repository or an old state alone hides nothing.
    assert.equal(projects.find((entry) => entry.projectId === 'quiet-11223344').scheduler.health, 'stopped');

    const live = structuredClone(STATUS);
    live.projects = live.projects.filter((entry) => !entry.orphaned);
    live.machine = { ...live.machine, projectCount: 3, orphanedCount: 0, idleCount: 1, operatorItems: 1 };
    const { runningCount, ...same } = overview(live).machine;
    assert.equal(runningCount, 1, 'the running rule counts this one, not the document');
    assert.deepEqual(same, { projectCount: live.machine.projectCount, activeWorkers: live.machine.activeWorkers, operatorItems: live.machine.operatorItems },
        "without an old record the other figures are the document's machine counts");

    const older = structuredClone(STATUS);
    for (const entry of older.projects) delete entry.orphaned;
    assert.equal(overview(older).projects.length, 4, 'a document without the mark hides nothing');
    assert.deepEqual(overview(null), { projects: [], running: [], notRunning: [], hidden: 0, hiddenRecords: [], machine: null });
});

const factory = (title, extra = {}) => ({ ...project('quiet-11223344'), projectId: `${title.toLowerCase()}-00000000`, name: title.toLowerCase(), title, ...extra });
const alive = { health: 'healthy', alive: true };
const dead = { health: 'dead', alive: false };
const rowsOf = (entries) => new Map(Object.entries(entries));
const PROVIDERS = {
    ready: { runtime: 'claude', process: 'running' }, stopped: { runtime: 'claude', process: 'stopped' }, unknown: { runtime: 'claude', process: 'unknown' },
};

test('one rule says whether a factory runs, and the button follows it for every scheduler and provider', () => {
    const cases = [
        // scheduler, setting, running for a provider that is ready, stopped, unknown
        [alive, true, [true, true, true]], [dead, true, [false, false, false]],
        [dead, false, [true, false, false]], [alive, false, [true, false, false]],
        // A live scheduler with a problem still runs the factory.
        [{ health: 'stale', alive: true }, true, [true, true, true]], [{ health: 'failing', alive: true }, true, [true, true, true]],
    ];
    for (const [scheduler, schedulerEnabled, expected] of cases) {
        for (const [index, name] of Object.keys(PROVIDERS).entries()) {
            const entry = factory('Alpha', { scheduler });
            const row = { ...PROVIDERS[name], schedulerEnabled };
            const label = `scheduler ${scheduler.health}, enabled ${schedulerEnabled}, provider ${name}`;
            assert.equal(factoryRunning(entry, row), expected[index], label);
            assert.deepEqual(startStopButton(entry, row), expected[index] ? { action: 'stop', label: 'Stop', busy: false } : { action: 'start', label: 'Start', busy: false }, label);
            assert.equal(runState(entry, row), expected[index] ? 'running' : 'stopped', label);
        }
    }
    const disabled = (row) => factoryRunning(factory('Alpha', { scheduler: dead }), { schedulerEnabled: false, ...row });
    assert.deepEqual([{ runtime: 'codex', process: 'idle' }, { runtime: 'codex', process: 'saved thread' }, { runtime: 'google', process: 'on demand' },
        { runtime: 'google', process: 'not started' }, { runtime: 'codex', process: 'unknown', attached: true }].map(disabled), [true, false, true, false, true]);
    assert.equal(factoryRunning({ projectId: 'x-00000000', ok: false, scheduler: alive }, PROVIDERS.ready), false, 'an unreadable factory is not running');
});

test('a started factory without work reads running, and a paused one paused only while it runs', () => {
    const started = factory('Alpha', { scheduler: alive });
    assert.equal(started.state, 'idle');
    assert.equal(runState(started, PROVIDERS.stopped), 'running', 'an idle Claude process does not stop the factory');
    assert.equal(runState({ ...started, paused: true }, PROVIDERS.ready), 'paused');
    assert.equal(startStopButton({ ...started, paused: true }, PROVIDERS.ready).action, 'stop');
    assert.equal(runState(factory('Alpha', { scheduler: dead, paused: true }), PROVIDERS.ready), 'stopped');
});

test('a missing launcher row leaves the scheduler to decide, and offers no action before the first check', () => {
    const stopped = factory('Alpha', { scheduler: dead });
    const started = factory('Alpha', { scheduler: alive });
    assert.deepEqual([runState(stopped), runState(started)], ['stopped', 'running']);
    assert.equal(runState(stopped, undefined, false), 'checking');
    assert.equal(runState(stopped, { favorite: true }, false), 'checking', 'a star saved during the check says nothing about the provider');
    assert.deepEqual(startStopButton(stopped, undefined, { checked: false }), { action: null, label: 'Checking...', busy: true });
    assert.equal(startStopButton(started, undefined, { checked: false }).action, 'stop');
    assert.equal(runState(stopped, PROVIDERS.stopped, false), 'stopped');
    assert.equal(runState({ ok: false }, undefined, false), 'stopped');
});

test('the factory screen reads the launcher rows once, again only while the scheduler is disabled, and never for an old record', () => {
    const entry = factory('Alpha', { scheduler: dead });
    assert.equal(factoryNeedsLaunchers(entry, undefined, false), true, 'the first read');
    for (const row of [PROVIDERS.ready, { ...PROVIDERS.ready, schedulerEnabled: true }, undefined]) assert.equal(factoryNeedsLaunchers(entry, row, true), false);
    assert.equal(factoryNeedsLaunchers(entry, { ...PROVIDERS.stopped, schedulerEnabled: false }, true), true, 'the provider decides');
    for (const none of [null, project('old-55667788'), { projectId: 'x-00000000', ok: false }]) {
        assert.deepEqual([factoryNeedsLaunchers(none, undefined, false), factoryNeedsLaunchers(none, { schedulerEnabled: false }, true)], [false, false]);
    }
});

test('the button names the action under way until the status shows its outcome', () => {
    const stopped = factory('Alpha', { scheduler: dead });
    const started = factory('Alpha', { scheduler: alive });
    const starting = { action: 'start', label: 'Starting...', busy: true };
    const stopping = { action: 'stop', label: 'Stopping...', busy: true };
    assert.deepEqual(startStopButton(stopped, PROVIDERS.ready, { notice: { busy: true, action: 'start' } }), starting);
    assert.deepEqual(startStopButton(started, PROVIDERS.ready, { notice: { busy: true, action: 'stop' } }), stopping);
    assert.equal(startStopButton(started, PROVIDERS.ready, { notice: { busy: true, action: 'favorite' } }).label, 'Stop');
    assert.equal(startStopButton(started, PROVIDERS.ready, { notice: { action: 'stop', error: true } }).label, 'Stop', 'a failed stop can be tried again');
    assert.deepEqual(startStopButton(stopped, PROVIDERS.ready, { settling: { running: true } }), starting, 'the status has not caught up');
    assert.deepEqual(startStopButton(started, PROVIDERS.ready, { settling: { running: false } }), stopping);
    assert.equal(startStopButton(started, PROVIDERS.ready, { settling: { running: true } }).label, 'Stop');
});

test('only an action that starts or stops the factory changes the outcome the button waits for, long enough for two status reads', () => {
    const wait = { started: true, 'scheduler-start': true, 'scheduler-restart': true, stopped: false, 'scheduler-stop': false };
    for (const [result, running] of Object.entries(wait)) assert.deepEqual(settlingAfter(result, PROVIDERS.ready), { running }, result);
    for (const result of ['provider-ready', 'provider-stopped', 'starting', 'attached', 'link', 'codex', 'toString', undefined]) assert.equal(settlingAfter(result, PROVIDERS.ready), null, result);
    assert.equal(settlingAfter('started', { ...PROVIDERS.ready, schedulerEnabled: false }), null, 'the provider decides, and the session check reads it');
    assert.deepEqual(['start', 'stop', 'scheduler-start', 'scheduler-stop', 'scheduler-restart'].map(changesRunning), [true, true, true, true, true]);
    assert.deepEqual(['terminal', 'chat', 'provider-start', 'provider-stop', 'favorite', 'automatic'].map(changesRunning), [false, false, false, false, false, false]);
    const restarted = startStopControl(factory('Alpha', { scheduler: dead }), PROVIDERS.ready, { settling: settlingAfter('scheduler-restart', PROVIDERS.ready) });
    assert.deepEqual([restarted.label, restarted.send], ['Starting...', null]);
    // The read that was in flight, the gap after it, one probe, and the read that shows the outcome.
    assert.ok(SETTLE_MS >= STATUS_CHANGE_MIN_MS + PROBE_INTERVAL_MS + 2 * 10_000);
});

test('every guard of the Start/Stop button blocks the press, and nothing else does', () => {
    const stopped = factory('Alpha', { scheduler: dead });
    const started = factory('Alpha', { scheduler: alive });
    const manual = (row) => ({ ...row, schedulerEnabled: false });
    const codex = { runtime: 'codex', process: 'idle' };
    const send = (entry, row, state) => {
        const control = startStopControl(entry, row, state);
        assert.equal(control.blocked, control.send === null);
        return control.send;
    };
    assert.deepEqual([send(stopped, PROVIDERS.stopped), send(started, PROVIDERS.stopped), send(started, PROVIDERS.unknown)], ['start', 'stop', 'stop']);
    const blocked = {
        'a pending launch or rotation': [{ ...PROVIDERS.ready, pending: true }],
        'an action of another page': [{ ...PROVIDERS.ready, busy: true }],
        'an action of this page': [PROVIDERS.ready, { notice: { busy: true, action: 'terminal' } }],
        'Start favorites at work': [PROVIDERS.ready, { batch: true }],
        'a failed session check': [PROVIDERS.ready, { error: 'no answer' }],
        'an unavailable provider': [{ favorite: true }], 'an unknown provider': [{ runtime: 'other' }], 'a missing row': [undefined],
    };
    for (const [label, [row, state]] of Object.entries(blocked)) {
        assert.deepEqual([send(stopped, row, state), send(started, row, state)], [null, null], label);
        if (!state?.notice) assert.deepEqual([send(stopped, row, { ...state, paired: false }), send(started, row, { ...state, paired: false })], ['start', 'stop'], `${label}: an unpaired press explains pairing`);
    }
    assert.equal(send(stopped, PROVIDERS.ready, { settling: { running: true }, paired: false }), null, 'an action under way blocks every page');
    assert.equal(send(stopped, undefined, { checked: false, paired: false }), null, 'the state is not known yet');
    // An attached Codex or Gemini terminal owns the session: close it before a stop. Claude's may stay open.
    for (const runtime of ['codex', 'google']) assert.deepEqual([send(started, { runtime, attached: true }), send(stopped, { runtime, attached: true })], [null, 'start'], runtime);
    assert.equal(send(started, { ...PROVIDERS.ready, attached: true }), 'stop');
    // Only a disabled scheduler can leave nothing to stop.
    const nothing = startStopControl(stopped, manual(codex));
    assert.deepEqual([nothing.label, nothing.nothingToStop, nothing.send], ['Stop', true, null]);
    for (const [entry, row] of [[stopped, manual({ ...codex, process: 'working' })], [stopped, manual(PROVIDERS.ready)], [started, codex], [started, manual(codex)]]) {
        assert.deepEqual([startStopControl(entry, row).nothingToStop, send(entry, row)], [false, 'stop']);
    }
    assert.equal(startStopControl(stopped, manual({ ...PROVIDERS.stopped, attached: true })).nothingToStop, false);
});

test('Stop asks first and says what happens with and without workers; no other action but Stop provider asks', () => {
    const entry = factory('Alpha');
    for (const action of ['start', 'terminal', 'chat', 'provider-start', 'scheduler-start', 'scheduler-stop', 'scheduler-restart', 'favorite']) assert.equal(launchConfirmation(entry, PROVIDERS.ready, action), null, action);
    assert.equal(launchConfirmation(entry, PROVIDERS.ready, 'stop'), ['Stop factory Alpha?', 'The scheduler stops and starts no new work.',
        'If no workers are running, Claude disconnects too. An active response may be interrupted.',
        'If workers are running, they finish their tasks and Claude stays connected. Stop Claude separately afterwards.',
        'Conversation history and the queue are kept.'].join('\n\n'));
    assert.match(launchConfirmation(entry, { runtime: 'codex' }, 'stop'), /If no workers are running, this Codex thread is interrupted too\.[^]*If workers are running, they finish/);
    assert.doesNotMatch(launchConfirmation(entry, { runtime: 'google' }, 'stop'), /no workers|disconnect|undefined/, 'Gemini has no session outside its terminal');
    assert.match(launchConfirmation(entry, PROVIDERS.ready, 'provider-stop'), /^Stop Claude for Alpha\?\n\nClaude will disconnect\./);
    assert.match(launchConfirmation(entry, { runtime: 'codex' }, 'provider-stop'), /^Stop Codex for Alpha\?\n\nOnly this thread/);
});

// No test can render the components: CI runs these tests without React. This
// one reads their source, so a decision above cannot be left out of the page.
test('the page sends, asks and sorts by these decisions', () => {
    const source = (name) => fs.readFileSync(new URL(`../ui/src/${name}`, import.meta.url), 'utf8');
    const controls = source('components/LaunchControls.jsx');
    assert.ok(controls.includes('onClick={() => { if (main.send) run(main.send); }}'));
    assert.match(controls, /const main = startStopControl\(project, launch\.rows\.get\(project\.projectId\), \{ \.\.\.launch, notice, settling: /);
    assert.match(controls, /const question = launchConfirmation\(project, row, action\);\s+if \(question && !window\.confirm\(question\)\) return;/);
    assert.ok(controls.includes('if (changesRunning(action)) settle(null);'));
    assert.ok(controls.includes('const value = settlingAfter(result.state, row);'));
    assert.match(controls, /setTimeout\(\(\) => setSettling\([^\n]+, SETTLE_MS\);/);
    assert.ok(controls.includes('startableFavorites(projects, launch.rows, launch)'));
    assert.ok(source('pages/FactoryDetail.jsx').includes('useLaunchers((rows, checked) => factoryNeedsLaunchers(project, rows.get(projectId), checked))'));
    assert.match(controls, /const reads = needed\(rows, checked\);\s+useEffect\(\(\) => \{\s+if \(!reads\) return undefined;/);
    assert.ok(source('pages/FactoryList.jsx').includes('overview(document, launch.rows)'));
});

test('the overview lists running factories first, each group by title, folder name and ID, and counts by the same rule', () => {
    const unreadable = { projectId: 'unread-00000000', name: 'Bad', ok: false, error: { message: 'bad' } };
    const projects = [
        factory('zulu', { scheduler: dead, operatorItems: [{ type: 'question', taskId: null, title: 'Asks' }] }), factory('bravo', { scheduler: alive }), factory('Yankee', { scheduler: alive, paused: true }),
        factory('Same', { projectId: 'b-00000000', name: 'two', scheduler: dead }), factory('same', { projectId: 'c-00000000', name: 'One', scheduler: dead }),
        factory('SAME', { projectId: 'a-00000000', name: 'Two', scheduler: dead }), unreadable, factory('Alpha', { scheduler: alive }), factory('Manual', { scheduler: dead, state: 'running' }),
    ];
    const document = { ...structuredClone(STATUS), projects };
    const rows = rowsOf({ 'manual-00000000': { ...PROVIDERS.ready, schedulerEnabled: false } });
    const ids = (list) => list.map((entry) => entry.projectId.replace('-00000000', ''));
    const shown = overview(document, rows);
    assert.deepEqual(ids(shown.running), ['alpha', 'bravo', 'manual', 'yankee']);
    assert.deepEqual(ids(shown.notRunning), ['unread', 'c', 'a', 'b', 'zulu'], 'equal titles go by folder name, then ID');
    assert.deepEqual(shown.projects, [...shown.running, ...shown.notRunning]);
    assert.deepEqual([shown.machine.runningCount, shown.machine.projectCount], [4, 9]);
    const withoutRows = overview(document);
    assert.deepEqual([withoutRows.machine.runningCount, ids(withoutRows.notRunning).includes('manual')], [3, true], 'a worker alone does not make it running');
    projects.find((entry) => entry.projectId === 'zulu-00000000').scheduler = alive;
    assert.equal(ids(overview(document, rows).running).at(-1), 'zulu', 'a start moves the factory to the first group');
});

test('Start favorites takes the favorites that are not running, unless a launch is pending or the provider is unknown', () => {
    const projects = ['Stopped', 'Started', 'Connected', 'Manual', 'Pending', 'Busy', 'Plain', 'Norow', 'Nosession'].map((title) => factory(title, { scheduler: title === 'Started' ? alive : dead }));
    projects.push({ projectId: 'unread-00000000', ok: false });
    const favorite = { ...PROVIDERS.stopped, favorite: true };
    const rows = rowsOf({
        'stopped-00000000': favorite, 'started-00000000': favorite, 'connected-00000000': { ...favorite, process: 'running' },
        'manual-00000000': { ...favorite, process: 'running', schedulerEnabled: false }, 'pending-00000000': { ...favorite, pending: true },
        'busy-00000000': { ...favorite, busy: true }, 'plain-00000000': { ...favorite, favorite: false }, 'nosession-00000000': { favorite: true }, 'unread-00000000': favorite,
    });
    assert.deepEqual(startableFavorites(projects, rows).map(factoryTitle), ['Stopped', 'Connected']);
    assert.deepEqual(startableFavorites(projects, rows, { notice: { 'stopped-00000000': { busy: true } }, settling: { 'connected-00000000': { running: true } } }), [], 'their start is under way');
    assert.deepEqual(startableFavorites(projects, rows, { notice: { 'stopped-00000000': { message: 'Failed', error: true } }, settling: { 'connected-00000000': { running: false } } }).length, 2);
    // Start would leave the scheduler alone: only a provider that is not ready gives it something to do.
    const apart = (process) => rowsOf({ 'stopped-00000000': { ...favorite, process, schedulerAuto: false } });
    assert.deepEqual([apart('running'), apart('stopped')].map((each) => startableFavorites(projects, each).length), [0, 1]);
    assert.equal(factoryRunning(projects[0], apart('running').get('stopped-00000000')), false, 'the running rule stays the same');
});

test('the runtime folder joins like the service does, and removal is offered only on this computer', () => {
    assert.equal(runtimeFolder({ projectId: 'a-00000000', runtimeHome: 'C:\\Runtime\\' }), 'C:\\Runtime\\projects\\a-00000000');
    assert.equal(runtimeFolder({ projectId: 'a-00000000', runtimeHome: '/home/me/runtime' }), '/home/me/runtime/projects/a-00000000');
    assert.equal(runtimeFolder({ projectId: '..', runtimeHome: 'C:\\Runtime' }), null);
    assert.equal(runtimeFolder({ projectId: 'a-00000000', runtimeHome: '' }), null);
    assert.deepEqual(['127.0.0.1', 'localhost', 'laptop.tail1234.ts.net'].map((hostname) => isLocalPage({ hostname })), [true, true, false]);
});

test('an old record lists every copy of its ID; a recent copy needs -Force and a plugin checkout copy -IncludePluginRuntime; the service agrees', () => {
    const now = Date.parse('2026-12-21T12:00:00Z');
    const record = { projectId: 'old-55667788', runtimeHome: 'C:\\FactoryRuntime', orphaned: true, ok: true, orphanReason: 'repository-unknown', freshness: { stateWrittenAt: '2026-12-20T12:00:00.0000000Z' } };
    const shadowed = [{ projectId: 'OLD-55667788', runtimeHome: 'C:\\src\\plugin\\runtime', stateWrittenAt: '2026-11-01T00:00:00Z' }, { projectId: 'other-00000000', runtimeHome: 'C:\\src\\plugin\\runtime' }];
    const machine = { shadowedProjects: shadowed, pluginRuntimeHomes: ['C:\\src\\plugin\\runtime\\'] };
    const shown = oldRecord(record, shadowed, now, machine.pluginRuntimeHomes);
    assert.deepEqual(shown.copies, ['C:\\FactoryRuntime\\projects\\old-55667788', 'C:\\src\\plugin\\runtime\\projects\\OLD-55667788']);
    assert.deepEqual(shown.copies, server.recordFolders({ machine }, record), 'the folders the page confirms are the ones the service checks');
    assert.deepEqual(server.recordCopies({ machine }, record).filter((copy) => copy.pluginRuntime).map((copy) => copy.folder), shown.pluginRuntimeFolders);
    assert.deepEqual(shown.pluginRuntimeFolders, ['C:\\src\\plugin\\runtime\\projects\\OLD-55667788']);
    assert.equal(shown.recentlyWritten, true);
    assert.deepEqual([shown.preview, shown.command], ['factory purge record old-55667788 -AllCopies', 'factory purge record old-55667788 -AllCopies -Force -IncludePluginRuntime -Yes']);
    const text = removalConfirmation(shown);
    for (const folder of shown.copies) assert.ok(text.includes(folder), text);
    assert.match(text, /2 copies in different runtime homes/);
    assert.match(text, /The copy C:\\FactoryRuntime\\projects\\old-55667788 was last written 2026-12-20T12:00:00\.0000000Z, within the last 7 days: it may still be a live factory/);
    assert.match(pluginRuntimeConfirmation(shown), /inside the runtime folder of a plugin checkout[^]*C:\\src\\plugin\\runtime\\projects\\OLD-55667788/);
    // Only the legacy copy is recent: -Force still applies, as factory purge record checks every copy.
    const legacyRecent = oldRecord({ ...record, freshness: { stateWrittenAt: '2026-12-01T00:00:00Z' } }, [{ ...shadowed[0], stateWrittenAt: '2026-12-21T11:00:00Z' }], now);
    assert.deepEqual([legacyRecent.recentlyWritten, legacyRecent.recentCopies.map((copy) => copy.folder), legacyRecent.pluginRuntimeFolders], [true, ['C:\\src\\plugin\\runtime\\projects\\OLD-55667788'], []]);
    const weekOld = { ...record, freshness: { stateWrittenAt: '2026-12-13T12:00:00Z' } };
    const missing = { ...record, orphanReason: 'repository-missing' };
    // A missing repository can be an unplugged drive: a recent one needs -Force too.
    assert.deepEqual([record, weekOld, missing].map((entry) => isRecentRecord(entry, now)), [true, false, true]);
    assert.deepEqual([record, weekOld, missing].map((entry) => server.isRecentWrite(entry.freshness.stateWrittenAt, now)), [true, false, true]);
    assert.equal(isRecentWrite(null, now), false);
    const single = oldRecord(weekOld, [], now);
    assert.deepEqual([single.copies.length, single.command, pluginRuntimeConfirmation(single)], [1, 'factory purge record old-55667788 -Yes', null]);
    assert.doesNotMatch(removalConfirmation(single), /copies|7 days/);
});

test('a record still recorded as active is removed from PowerShell only, with -Force in the command', () => {
    const now = Date.parse('2026-12-21T12:00:00Z');
    const record = { projectId: 'old-55667788', runtimeHome: 'C:\\FactoryRuntime', orphaned: true, ok: true, recordedActive: true, freshness: { stateWrittenAt: '2026-11-01T00:00:00Z' } };
    const active = oldRecord(record, [], now);
    assert.deepEqual([active.recordedActive, active.recentlyWritten, active.command], [true, false, 'factory purge record old-55667788 -Force -Yes']);
    assert.match(recordedActiveNote(active), /^Remove from PowerShell only: .*with -Force\.$/);
    // Also when only a copy in another home records it; the service agrees.
    const shadowed = [{ projectId: 'OLD-55667788', runtimeHome: 'C:\\src\\plugin\\runtime', stateWrittenAt: '2026-11-01T00:00:00Z', recordedActive: true }];
    const idle = { ...record, recordedActive: false };
    assert.equal(oldRecord(idle, shadowed, now).command, 'factory purge record old-55667788 -AllCopies -Force -Yes');
    assert.deepEqual(server.recordCopies({ machine: { shadowedProjects: shadowed } }, idle).map((copy) => copy.recordedActive), [false, true]);
    // The command refuses a recent one even with -Force.
    assert.match(recordedActiveNote(oldRecord({ ...record, freshness: { stateWrittenAt: '2026-12-20T12:00:00Z' } }, [], now)), /refuses it until the state is older\.$/);
    assert.equal(recordedActiveNote(oldRecord(idle, [], now)), null);
});

test('a direct link to an old record gets a notice instead of a factory screen', () => {
    const notice = orphanNotice(project('old-55667788'));
    assert.equal(notice.title, 'Old factory record');
    assert.match(notice.text, /^old-55667788 is an old factory record without a repository, not a live factory\. Its repository folder no longer exists: C:\\src\\old\./);
    assert.match(orphanNotice({ projectId: 'x-00000000', orphaned: true, orphanReason: 'repository-unknown' }).text, /Its repository cannot be determined\./);
    assert.equal(orphanNotice(project('example-0a1b2c3d')), null);
    assert.equal(orphanNotice(project('quiet-11223344')), null, 'a stopped factory is a factory');
    assert.equal(orphanNotice(null), null);
});

test('the tab title names the factory by its title, and the task of a conversation', () => {
    assert.equal(pageTitle('overview'), 'Factory console');
    assert.equal(pageTitle('factory', { projectId: 'example-0a1b2c3d' }, STATUS), 'ExampleShop \u00B7 Factory console');
    assert.equal(pageTitle('conversation', { projectId: 'example-0a1b2c3d', taskId: 'T-42' }, STATUS), 'Add export \u00B7 ExampleShop \u00B7 Factory console');
    assert.equal(pageTitle('conversation', { projectId: 'example-0a1b2c3d', taskId: 'T-99' }, STATUS), 'T-99 \u00B7 ExampleShop \u00B7 Factory console');
    assert.equal(pageTitle('metrics-factory', { projectId: 'nope-00000000' }, STATUS), 'Metrics \u00B7 nope-00000000 \u00B7 Factory console', 'an unknown factory keeps its ID');
    assert.equal(pageTitle('inbox'), 'Inbox \u00B7 Factory console');
    assert.equal(pageTitle(undefined), 'Factory console');
});

test('a finished task is named from the finished list of the status document', () => {
    const example = { ...project('example-0a1b2c3d'), finishedTasks: [{ taskId: 'local:20261201-101010-0a0b0c0d', title: 'Archived export', status: 'done', finishedAt: null }] };
    assert.equal(taskEntry(example, 'T-42').title, 'Add export');
    assert.equal(taskEntry(example, 'local:20261201-101010-0a0b0c0d').title, 'Archived export');
    assert.equal(taskEntry(example, 'T-404'), null);
    assert.equal(taskEntry(null, 'T-42'), null);
    const document = { projects: [example] };
    assert.equal(pageTitle('conversation', { projectId: 'example-0a1b2c3d', taskId: 'local:20261201-101010-0a0b0c0d' }, document), 'Archived export \u00B7 ExampleShop \u00B7 Factory console');
});
