import assert from 'node:assert/strict';
import test from 'node:test';
import * as server from '../server/contracts.js';
import { factorySubtitle, factoryTitle, isOrphaned, orphanNotice, orphanReasonText, overview, pageTitle } from '../ui/src/factories.js';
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
    assert.deepEqual(projects.map((entry) => entry.projectId), ['example-0a1b2c3d', 'quiet-11223344', 'broken-0badf00d']);
    assert.equal(hidden, 1);
    // The line that says how many are left out opens a read-only list of them.
    assert.deepEqual(hiddenRecords, [{ projectId: 'old-55667788', title: 'OldShop', orphanReason: 'repository-missing' }]);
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
