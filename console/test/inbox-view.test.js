import assert from 'node:assert/strict';
import test from 'node:test';
import { buildInbox } from '../server/inbox.js';
import { inboxKey, inboxWaiting, taskInbox } from '../ui/src/inbox-view.js';
import { fixture } from './fixtures.js';

const reads = () => new Map([['example-0a1b2c3d', { records: fixture('questions-v1.json').records, error: null }]]);

test('the inbox is read again when a decision or an operator item changes, not on other pushes', () => {
    const status = { document: fixture('status-v1.json') };
    const key = inboxKey(status);
    const moved = structuredClone(status);
    moved.document.projects[0].tasks[1].stageAgeSeconds = 99;
    assert.equal(inboxKey(moved), key);
    moved.document.projects[0].operatorItems.push({ type: 'blocked', taskId: null, since: '2026-12-20T09:00:00Z' });
    assert.notEqual(inboxKey(moved), key, 'a new factory item');
    assert.equal(inboxKey(null), '');
});

test('the header badge and the task links come from the inbox read', () => {
    const inbox = buildInbox(fixture('status-v1.json'), reads());
    assert.equal(inboxWaiting(inbox), inbox.counts.waiting);
    assert.equal(inboxWaiting(null), null);
    assert.deepEqual(taskInbox(inbox, 'example-0a1b2c3d', 'T-43'), { records: 1, questions: 2, decision: false, other: 0 });
    assert.deepEqual(taskInbox(inbox, 'example-0a1b2c3d', 'T-42'), { records: 0, questions: 0, decision: true, other: 0 });
    assert.deepEqual(taskInbox(inbox, 'example-0a1b2c3d', 'T-99'), { records: 0, questions: 0, decision: false, other: 0 }, 'a running task has no questions');
    assert.deepEqual(taskInbox(null, 'example-0a1b2c3d', 'T-43'), { records: 0, questions: 0, decision: false, other: 0 });
});
