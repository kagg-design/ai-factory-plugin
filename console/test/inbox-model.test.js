import assert from 'node:assert/strict';
import path from 'node:path';
import test from 'node:test';
import { ReadModel } from '../server/read-model.js';
import { event, fakeSources, fixture } from './helpers.js';

const EXAMPLE_DATA = path.join('C:\\FactoryRuntime', 'projects', 'example-0a1b2c3d');
const model = (sources, options = {}) => new ReadModel({ sources, questionMinIntervalMs: 0, ...options });

// The fixture machine with `count` factories that all have a repository and open records.
function machine(count) {
    const status = fixture('status-v1.json');
    const template = status.projects[0];
    status.projects = Array.from({ length: count }, (_, index) => ({ ...structuredClone(template), projectId: `f${index}-0a1b2c3d`, repositoryPath: `C:\\src\\f${index}` }));
    const questions = Object.fromEntries(status.projects.map((project) => {
        const list = fixture('questions-v1.json');
        list.projectId = project.projectId;
        list.records = list.records.filter((record) => record.projectId === 'example-0a1b2c3d').map((record) => ({ ...record, projectId: project.projectId }));
        return [project.repositoryPath, list];
    }));
    return { status, questions };
}

const questionReads = (sources) => sources.calls.filter(([name]) => name === 'questions').map(([, repository]) => repository);

test('a status change reads the questions again only for the factory that changed', async () => {
    const sources = fakeSources(machine(3));
    const readModel = model(sources);
    await readModel.getInbox();
    assert.deepEqual(questionReads(sources).sort(), ['C:\\src\\f0', 'C:\\src\\f1', 'C:\\src\\f2']);
    sources.state.status.projects[1].tasks[0].updatedAt = '2026-12-17T16:00:00Z';
    sources.state.status.projects[2].scheduler.heartbeatAgeSeconds = 99;
    await readModel.refreshStatus();
    await readModel.getInbox();
    assert.deepEqual(questionReads(sources).slice(3), ['C:\\src\\f1'], 'a volatile field and an unchanged factory read nothing');
});

test('question lists and inspect reads run at most two at a time', async () => {
    const sources = fakeSources({ ...machine(5), inspect: '\u251C\u2500 Plan summary: Add export\n' });
    let running = 0;
    let most = 0;
    const slow = (read) => async (...args) => {
        running++;
        most = Math.max(most, running);
        await new Promise((resolve) => setTimeout(resolve, 20));
        running--;
        return read(...args);
    };
    sources.readQuestions = slow(sources.readQuestions);
    sources.readTaskDetails = slow(sources.readTaskDetails);
    const readModel = model(sources);
    await Promise.all([readModel.getInbox(), ...[0, 1, 2, 3, 4].map((index) => readModel.getDecisionDetails(`f${index}-0a1b2c3d`, 'T-42'))]);
    assert.equal(most, 2);
    assert.equal(questionReads(sources).length, 5);
    assert.equal(sources.calls.filter(([name]) => name === 'inspect').length, 5);
});

test('a factory reads its questions again no sooner than the minimum interval', async (t) => {
    // The clock and the interval timer are driven by the test, not by wall time:
    // a slow runner neither skips the interval nor waits on an unref'd timer.
    t.mock.timers.enable({ apis: ['setTimeout'] });
    let clock = Date.parse('2026-12-17T16:00:00Z');
    const sources = fakeSources();
    const readModel = model(sources, { questionMinIntervalMs: 300, now: () => clock });
    try {
        await readModel.getInbox();
        const announced = new Promise((resolve) => readModel.once('questions', resolve));
        sources.state.questions['C:\\src\\example'].records[0].questions.push({ number: 3, id: 'q-3c3c3c3c3c3c3c3c', text: 'Warm the cache?', proposedAnswer: 'Yes' });
        readModel.invalidateQuestions('example-0a1b2c3d');
        clock += 299;
        const early = await readModel.getInbox();
        await readModel.getInbox();
        assert.equal(questionReads(sources).length, 1, 'the stale list is served inside the interval');
        assert.equal(early.groups[0].records[0].questions.length, 2);
        t.mock.timers.tick(0);
        await Promise.resolve();
        assert.equal(questionReads(sources).length, 1, 'no read before the interval ends');
        clock += 1;
        t.mock.timers.tick(1);
        assert.deepEqual(await announced, { projectId: 'example-0a1b2c3d' }, 'one read at the end of the interval announces the change');
        assert.equal(questionReads(sources).length, 2);
        assert.equal((await readModel.getInbox()).groups[0].records[0].questions.length, 3);
    } finally { await readModel.close(); }
});

test('a list read after an answer is kept as the current read', async () => {
    const sources = fakeSources();
    const readModel = model(sources, { questionMinIntervalMs: 60_000 });
    await readModel.getInbox();
    const list = await sources.readQuestions({ repositoryPath: 'C:\\src\\example', all: true });
    list.records = list.records.filter((record) => record.id !== 'qr-1f0c9a2b3c4d5e6f');
    readModel.questionsChanged('example-0a1b2c3d', list);
    const inbox = await readModel.getInbox();
    assert.ok(!inbox.groups.some((group) => group.records.some((record) => record.id === 'qr-1f0c9a2b3c4d5e6f')));
    assert.equal(questionReads(sources).length, 2, 'no further list read');
    await readModel.close();
});

test('the inbox reads each factory with a repository once and serves it from memory', async () => {
    const sources = fakeSources();
    const readModel = model(sources);
    const inbox = await readModel.getInbox();
    assert.deepEqual(inbox.groups.map((group) => group.key), ['example-0a1b2c3d/T-43', 'example-0a1b2c3d/T-44', 'example-0a1b2c3d/T-42']);
    assert.equal(inbox.status.error, null);
    await readModel.getInbox();
    assert.deepEqual(sources.calls.filter(([name]) => name === 'questions'), [['questions', 'C:\\src\\example', false]]);
});

test('a list of another factory is refused as a problem, its records unused', async () => {
    const list = fixture('questions-v1.json');
    list.projectId = 'elsewhere-99999999';
    const inbox = await model(fakeSources({ questions: { 'C:\\src\\example': list } })).getInbox();
    assert.equal(inbox.counts.records, 0);
    assert.equal(inbox.problems[0].kind, 'questions-ownership');
});

test('a question-record event marks the factory stale and announces it', async () => {
    const sources = fakeSources({ events: { [EXAMPLE_DATA]: { complete: true, passes: 1, events: [event(1, 'T-43', 'task.blocked')] } } });
    const readModel = model(sources);
    const announced = [];
    readModel.on('questions', (change) => announced.push(change));
    await readModel.getInbox();
    const project = (await readModel.findProject('example-0a1b2c3d')).project;
    await readModel.readProjectEvents(project);
    assert.equal(announced.length, 0, 'the first read is a baseline');
    sources.state.events[EXAMPLE_DATA].events.push(event(null, 'T-43', 'question-record.updated', { eventId: 'e-q1' }));
    const merged = sources.state.questions['C:\\src\\example'];
    merged.records[0].questions.push({ number: 3, id: 'q-3c3c3c3c3c3c3c3c', text: 'Warm the cache?', proposedAnswer: 'Yes' });
    await readModel.readProjectEvents(project);
    assert.deepEqual(announced, [{ projectId: 'example-0a1b2c3d' }]);
    const inbox = await readModel.getInbox();
    const records = inbox.groups.flatMap((group) => group.records).filter((record) => record.id === 'qr-1f0c9a2b3c4d5e6f');
    assert.equal(records.length, 1, 'the merged record is shown once');
    assert.equal(records[0].questions.length, 3);
    assert.equal(sources.calls.filter(([name]) => name === 'questions').length, 2);
});

test('the anchor of a record comes from its task conversation', async () => {
    const conversation = { taskId: 'T-43', indexed: true, sessions: [], missing: [], unscoped: [], paging: { offset: 0, limit: 1000, returned: 2, total: 2, nextOffset: null },
        messages: [{ anchor: 'c1:0:2', attempt: 1, sessionId: 'c1', timestamp: '2026-12-19T09:59:00Z' }, { anchor: 'c1:0:9', attempt: 1, sessionId: 'c1', timestamp: '2026-12-19T10:30:00Z' }] };
    const sources = fakeSources({ conversation });
    const readModel = model(sources);
    assert.deepEqual(await readModel.getQuestionAnchor('example-0a1b2c3d', 'qr-1f0c9a2b3c4d5e6f'),
        { projectId: 'example-0a1b2c3d', recordId: 'qr-1f0c9a2b3c4d5e6f', taskId: 'T-43', anchor: 'c1:0:2', error: null });
    assert.deepEqual(await readModel.getQuestionAnchor('example-0a1b2c3d', 'qr-3b3b3b3b3b3b3b3b'), { unknownRecord: true }, 'a foreign record has no anchor here');
    assert.equal(await readModel.getQuestionAnchor('nope-00000000', 'qr-1f0c9a2b3c4d5e6f'), null);
});

test('GO details come from factory inspect once per shown version', async () => {
    const sources = fakeSources({ inspect: '\u251C\u2500 Plan summary: Add export\n\u251C\u2500 Review risk: Big files\n' });
    const readModel = model(sources);
    const details = await readModel.getDecisionDetails('example-0a1b2c3d', 'T-42');
    assert.equal(details.version, 'awaiting-approval@2026-12-17T15:00:00Z');
    assert.equal(details.details.planSummary, 'Add export');
    assert.deepEqual(details.details.risks, ['Big files']);
    await readModel.getDecisionDetails('example-0a1b2c3d', 'T-42');
    assert.equal(sources.calls.filter(([name]) => name === 'inspect').length, 1);
    assert.deepEqual(await readModel.getDecisionDetails('example-0a1b2c3d', 'T-43'), { notWaiting: true });
});
