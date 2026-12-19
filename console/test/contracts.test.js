import assert from 'node:assert/strict';
import test from 'node:test';
import { checkStatusDocument, conversationProblems, findSequenceGaps, gapsWithin, projectDataPath, statusFingerprint } from '../server/contracts.js';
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
