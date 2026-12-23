import assert from 'node:assert/strict';
import test from 'node:test';
import { checkStatusDocument, conversationNotices, conversationProblems, findSequenceGaps, gapsWithin, isTaskId, projectDataPath, statusFingerprint, summarizeTasks } from '../server/contracts.js';
import { event, fixture } from './fixtures.js';

test('sequence gaps, a missing start and reordering are all reported', () => {
    const seqs = (list) => findSequenceGaps(list.map((seq) => event(seq, 'T-1')));
    assert.deepEqual(seqs([1, 2, 3]), []);
    assert.deepEqual(seqs([1, null, 2]), [], 'events outside a ledger commit carry no seq');
    assert.deepEqual(seqs([1, 4]), [{ kind: 'missing', afterSeq: 1, beforeSeq: 4, missing: 2 }]);
    assert.deepEqual(seqs([3, 4]), [{ kind: 'missing', afterSeq: 0, beforeSeq: 3, missing: 2 }]);
    assert.deepEqual(seqs([1, 3, 2]), [{ kind: 'missing', afterSeq: 1, beforeSeq: 3, missing: 1 }, { kind: 'out-of-order', afterSeq: 3, beforeSeq: 2, missing: 0 }]);
    assert.deepEqual(seqs([]), []);
    const gaps = seqs([1, 4, 5, 9]);
    assert.deepEqual(gapsWithin(gaps, [event(4, 'T-1'), event(5, 'T-1')]), [], 'gaps outside the task range are not attributed');
    assert.equal(gapsWithin(gaps, [event(1, 'T-1'), event(9, 'T-1')]).length, 2);
});

test('task IDs are the forms Factory stores, any adapter prefix included, and nothing else', () => {
    for (const id of ['9221713007953041', 'T-42', 'local:20260913-153041-6d37f6b0', 'incident:0f1e2d3c4b5a69788796a5b4c3d2e1f0', 'github:owner.repo-17', 'asana:42', 'local:a', `local:${'a'.repeat(128)}`,
        'jira:ABC-1', 'gitlab:17', 'my-adapter:x', 'a1:1', `${'a'.repeat(32)}:1`]) {
        assert.equal(isTaskId(id), true, id);
    }
    // A one-letter prefix is a drive path (c:foo), never an adapter.
    for (const id of ['', '-Command', 'local:', ':123', 'local:-x', 'Local:1', 'local:a:b', '1:2', 'local:a b', 'local:a/b', 'local:\u0000', `local:${'a'.repeat(129)}`,
        `${'a'.repeat(33)}:1`, 'c:foo', 'C:foo', 'c:\\foo', '-x:1', '1ab:2', 'my_adapter:1', 'a'.repeat(129), '../x', 'local:..\\x', null, 42]) {
        assert.equal(isTaskId(id), false, JSON.stringify(id));
    }
    assert.deepEqual(summarizeTasks([event(1, 'local:20260913-153041-6d37f6b0', 'task.done', { toStatus: 'done' })]).map((entry) => entry.taskId), ['local:20260913-153041-6d37f6b0'],
        'the event log summary keeps local tasks');
});

test('status checks accept only schema version 1 and ignore volatile fields for changes', () => {
    assert.equal(checkStatusDocument({ schemaVersion: 1, projects: [] }), null);
    assert.equal(checkStatusDocument({ schemaVersion: '1', projects: [] }).kind, 'status-schema');
    assert.equal(checkStatusDocument({ projects: [] }).kind, 'status-schema');
    assert.equal(checkStatusDocument([]).kind, 'status-invalid');
    assert.equal(checkStatusDocument({ schemaVersion: 1 }).kind, 'status-invalid');
    const a = { generatedAt: 'x', projects: [{ freshness: { stateAgeSeconds: 1 }, state: 'idle' }] };
    const b = { generatedAt: 'y', projects: [{ freshness: { stateAgeSeconds: 9 }, state: 'idle' }] };
    assert.equal(statusFingerprint(a), statusFingerprint(b));
    assert.notEqual(statusFingerprint(a), statusFingerprint({ ...b, projects: [{ state: 'running' }] }));
});

test('the project data directory comes only from a well-formed status entry', () => {
    assert.match(projectDataPath({ projectId: 'demo-01020304', runtimeHome: 'C:\\FactoryRuntime' }), /FactoryRuntime[\\/]projects[\\/]demo-01020304$/);
    for (const project of [{ projectId: '..', runtimeHome: 'C:\\R' }, { projectId: '.hidden', runtimeHome: 'C:\\R' }, { projectId: 'a/b', runtimeHome: 'C:\\R' }, { projectId: 'ok', runtimeHome: 'relative' }, {}]) {
        assert.equal(projectDataPath(project), null, JSON.stringify(project));
    }
});

test('every session that is not fully returned is a problem entry', () => {
    const problems = conversationProblems(fixture('sessions-problems.json'));
    assert.deepEqual(problems.map((problem) => [problem.kind, problem.sessionId, problem.attempt]),
        [['partial-last-line', 'c1', 1], ['missing', 'c2', 2], ['rejected', 'x3', 2], ['unreadable', 'c4', 2], ['unscoped', 'g5', 2]]);
    assert.match(problems[4].reason, /no timestamps/);
    assert.deepEqual(conversationProblems({ indexed: false, sessions: [], missing: [], unscoped: [] }).map((problem) => problem.kind), ['not-indexed']);
    const listedOnly = conversationProblems({ indexed: true, sessions: [], missing: [{ sessionId: 's9', role: 'worker', attempt: 1, reason: 'Transcript file is missing.' }], unscoped: [] });
    assert.deepEqual(listedOnly.map((problem) => [problem.kind, problem.sessionId]), [['missing', 's9']], 'a missing entry without a session row is still shown');
});

test('task summaries replay each task from its events, newest activity first', () => {
    const at = (time) => ({ ts: `2026-12-17T15:${time}:00Z` });
    const summaries = summarizeTasks([
        event(1, 'T-1', 'task.queued', { toStatus: 'queued', ...at('00') }),
        event(2, 'T-2', 'task.running', { toStatus: 'running', ...at('01') }),
        event(3, 'T-1', 'task.done', { toStatus: 'done', ...at('05') }),
        event(null, 'T-2', 'worker-session.started', at('06')),
        event(4, 'T-3', 'task.removed', { toStatus: null, ...at('03') }),
        event(5, '-bad', 'task.running', { toStatus: 'running', ...at('09') }),
    ]);
    assert.deepEqual(summaries.map((entry) => [entry.taskId, entry.status, entry.lastType, entry.count]),
        [['T-2', 'running', 'worker-session.started', 2], ['T-1', 'done', 'task.done', 2], ['T-3', 'removed', 'task.removed', 1]]);
    assert.equal(summaries[1].firstAt, '2026-12-17T15:00:00Z');
    assert.equal(summaries[1].lastSeq, 3);
    assert.equal(summarizeTasks([event(1, 'A'), event(2, 'B'), event(3, 'C')], 2).length, 2, 'the list is bounded');
});

test('turns the index cannot place and the absent reviewer entries are notices', () => {
    const notices = conversationNotices(fixture('sessions-problems.json'));
    assert.deepEqual(notices.map((notice) => [notice.kind, notice.sessionId, notice.count]),
        [['untimed', 'o6', 2], ['skipped-lines', 'o6', 1], ['no-reviewer-entries', null, null]]);
    assert.match(notices[0].reason, /2 turns without a timestamp/);
    assert.match(notices[2].reason, /no reviewer entries/);
    const reviewed = { sessions: [{ role: 'reviewer', sessionId: 'r1', untimed: 0, skippedLines: 0 }] };
    assert.deepEqual(conversationNotices(reviewed), [], 'a reviewer entry removes the notice');
    assert.deepEqual(conversationNotices(null), []);
});
