import assert from 'node:assert/strict';
import test from 'node:test';
import { buildInbox, parseInspectDetails, questionAnchor } from '../server/inbox.js';
import { fixture } from './fixtures.js';

const reads = (list = fixture('questions-v1.json')) => new Map([['example-0a1b2c3d', { records: list.records, error: null }]]);

test('open records and GO items are grouped by task, newest first', () => {
    const inbox = buildInbox(fixture('status-v1.json'), reads());
    assert.deepEqual(inbox.groups.map((group) => group.key), ['example-0a1b2c3d/T-43', 'example-0a1b2c3d/T-44', 'example-0a1b2c3d/T-42']);
    const [first, second, third] = inbox.groups;
    assert.equal(first.factory, 'ExampleShop', 'a group names its factory by the status title');
    assert.equal(first.factoryName, 'example', 'and carries the folder name to show beside it');
    assert.equal(first.title, 'Fix import');
    assert.deepEqual(first.records.map((record) => record.id), ['qr-1f0c9a2b3c4d5e6f']);
    assert.deepEqual(first.records[0].questions.map((question) => question.number), [1, 2], 'questions are numbered in order');
    assert.equal(first.records[0].questions[0].answeredBefore, true);
    assert.equal(first.records[0].questions[0].previousAnswer.choice, 'yes');
    assert.equal(first.records[0].requiresHuman, true);
    assert.equal(first.records[0].version, '2026-12-19T10:05:00.0000000Z');
    assert.equal(first.records[0].context, 'Cache layer');
    assert.equal(second.records[0].answerable, false);
    assert.match(second.records[0].blocker, /not blocked/);
    assert.equal(second.title, null, 'a task the status does not list keeps its ID');
    assert.equal(third.records.length, 0);
    assert.deepEqual(third.decision, {
        kind: 'go', label: 'GO', stage: 'awaiting-approval', owner: 'operator', stateText: third.decision.stateText,
        reason: "Waiting for the operator's go decision.", command: 'factory go T-42', since: '2026-12-17T15:00:00Z',
        updatedAt: '2026-12-17T15:00:00Z', version: 'awaiting-approval@2026-12-17T15:00:00Z', actions: ['go', 'reject'],
    });
    assert.deepEqual(inbox.counts, { records: 2, questions: 3, decisions: 1 });
});

test('an old factory record is not in the inbox; a document without the mark hides nothing', () => {
    const status = fixture('status-v1.json');
    assert.equal(buildInbox(status, reads()).groups.some((group) => group.projectId === 'old-55667788'), false);
    for (const project of status.projects) { delete project.orphaned; delete project.title; }
    const older = buildInbox(status, reads());
    const old = older.groups.find((group) => group.projectId === 'old-55667788');
    assert.equal(old?.decision?.kind, 'go', 'an older status document shows every factory');
    assert.equal(old.factory, 'old', 'without a title the group is named by name');
});

test("a record of another factory and a closed record are never shown", () => {
    const inbox = buildInbox(fixture('status-v1.json'), reads());
    assert.equal(inbox.groups.flatMap((group) => group.records).some((record) => record.id === 'qr-3b3b3b3b3b3b3b3b'), false);
    const list = fixture('questions-v1.json');
    list.records[0].status = 'answered';
    assert.equal(buildInbox(fixture('status-v1.json'), reads(list)).counts.records, 1);
});

test('a repeated question merged into the open record is shown once', () => {
    const list = fixture('questions-v1.json');
    const merged = structuredClone(list.records[0]);
    merged.questions.push({ number: 3, id: 'q-3c3c3c3c3c3c3c3c', text: 'Warm the cache?', proposedAnswer: 'Yes' });
    merged.updatedAt = '2026-12-19T10:07:00.0000000Z';
    list.records = [merged, list.records[0], list.records[1]];
    const inbox = buildInbox(fixture('status-v1.json'), reads(list));
    const records = inbox.groups.flatMap((group) => group.records).filter((record) => record.id === merged.id);
    assert.equal(records.length, 1);
    assert.equal(records[0].questions.length, 3);
});

test('a factory without a repository or with a failed read is a visible problem', () => {
    const map = reads();
    map.set('example-0a1b2c3d', { records: [], error: { kind: 'questions-read', message: 'pwsh failed' } });
    const inbox = buildInbox(fixture('status-v1.json'), map);
    assert.deepEqual(inbox.problems.map((problem) => problem.kind), ['questions-read', 'repository-unresolved']);
    assert.equal(inbox.groups.length, 1, 'the GO item stays');
});

test('the anchor is the last message of the asking attempt before the record was created', () => {
    const messages = [
        { anchor: 'c0:0:4', attempt: 0, sessionId: 'c0', timestamp: '2026-12-19T09:00:00.000Z' },
        { anchor: 'c1:0:2', attempt: 1, sessionId: 'c1', timestamp: '2026-12-19T09:59:00.000Z' },
        { anchor: 'o1:0:9', attempt: 1, sessionId: 'o1', timestamp: '2026-12-19T09:59:30.000Z' },
        { anchor: 'c1:0:7', attempt: 1, sessionId: 'c1', timestamp: '2026-12-19T10:01:00.000Z' },
    ];
    const record = { attempt: 1, sessionId: 'c1', createdAt: '2026-12-19T10:00:00.0000000Z' };
    assert.equal(questionAnchor(messages, record), 'c1:0:2');
    assert.equal(questionAnchor(messages, { ...record, sessionId: '' }), 'o1:0:9');
    assert.equal(questionAnchor(messages, { ...record, createdAt: '2026-12-01T00:00:00Z' }), 'c1:0:7', 'no earlier message: the attempt\'s latest');
    assert.equal(questionAnchor(messages, { ...record, attempt: 5 }), null);
});

test('plan, review risks and My Call come from factory inspect', () => {
    const text = [
        '\u256D\u2500 T-42 \u2500 Add export',
        '\u251C\u2500 Plan summary: Add a CSV export',
        '\u251C\u2500 Plan approach: Stream rows from the query and write them',
        '\u2502  in batches of 500',
        '\u251C\u2500 Review: approved',
        '\u251C\u2500 My Call: Changes user-visible behavior',
        '\u251C\u2500 Review risk: Large exports hold a connection',
        '\u251C\u2500 Review risk: No pagination test',
        '\u2570\u2500 Next: factory go T-42',
    ].join('\n');
    assert.deepEqual(parseInspectDetails(text), {
        planSummary: 'Add a CSV export', planApproach: 'Stream rows from the query and write them in batches of 500', review: 'approved',
        reviewSummary: null, myCall: 'Changes user-visible behavior', risks: ['Large exports hold a connection', 'No pagination test'], rollback: [],
    });
});
