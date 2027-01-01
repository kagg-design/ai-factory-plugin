import assert from 'node:assert/strict';
import test from 'node:test';
import * as server from '../server/contracts.js';
import { byNeed, factorySubtitle, factoryTitle, isLocalPage, isOrphaned, isRecentRecord, isRecentWrite, needRank, oldRecord, orphanNotice, orphanReasonText, overview, pageTitle, pluginRuntimeConfirmation, recordedActiveNote, removalConfirmation, runtimeFolder, taskEntry } from '../ui/src/factories.js';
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
    assert.deepEqual(projects.map((entry) => entry.projectId), ['broken-0badf00d', 'example-0a1b2c3d', 'quiet-11223344'], 'by need, then by title');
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
    const { machine: same } = overview(live);
    assert.deepEqual(same, { projectCount: live.machine.projectCount, runningCount: live.machine.runningCount, activeWorkers: live.machine.activeWorkers, operatorItems: live.machine.operatorItems },
        "without an old record the figures are the document's machine counts");

    const older = structuredClone(STATUS);
    for (const entry of older.projects) delete entry.orphaned;
    assert.equal(overview(older).projects.length, 4, 'a document without the mark hides nothing');
    assert.deepEqual(overview(null), { projects: [], hidden: 0, hiddenRecords: [], machine: null });
});

test('the overview lists factories by need: waiting or with a problem, then working, then idle; by title within a group', () => {
    const base = project('quiet-11223344');
    const idle = (title, extra = {}) => ({ ...structuredClone(base), projectId: `${title.toLowerCase()}-00000000`, title, ...extra });
    const waiting = idle('Zulu', { operatorItems: [{ type: 'question', taskId: null, title: 'Asks' }] });
    const deadWithWork = idle('Yankee', { scheduler: { health: 'dead', actionRequired: true }, counts: { ...base.counts, nativeRunnable: 2 } });
    const deadIdle = idle('Bravo', { scheduler: { health: 'dead', actionRequired: false } });
    const working = idle('Xray', { capacity: { limit: 1, activeWorkers: 1, available: 0 } });
    const aiActions = idle('Whiskey', { counts: { ...base.counts, orchestratorItems: 4 } });
    const unfinished = idle('Victor', { counts: { ...base.counts, unfinished: 1 } });
    const unreadable = { projectId: 'unread-00000000', name: 'unread', ok: false, error: { message: 'bad' } };
    const quiet = idle('alpha');
    assert.deepEqual([quiet, deadIdle, working, aiActions, unfinished, waiting, deadWithWork, unreadable].map(needRank), [2, 2, 1, 1, 1, 0, 0, 0]);
    const order = [quiet, deadIdle, working, aiActions, unfinished, waiting, deadWithWork, unreadable].sort(byNeed).map(factoryTitle);
    assert.deepEqual(order, ['unread', 'Yankee', 'Zulu', 'Victor', 'Whiskey', 'Xray', 'alpha', 'Bravo'], 'case does not change the order within a group');
    const document = { ...structuredClone(STATUS), projects: [quiet, working, waiting] };
    assert.deepEqual(overview(document).projects.map(factoryTitle), ['Zulu', 'Xray', 'alpha']);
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
