import assert from 'node:assert/strict';
import test from 'node:test';
import { keptAnswers } from '../ui/src/answer-state.js';

const SHOWN = [
    { number: 1, id: 'q-1a1a1a1a1a1a1a1a', text: 'Use Redis?', proposedAnswer: 'Yes' },
    { number: 2, id: 'q-2b2b2b2b2b2b2b2b', text: 'Which TTL?', proposedAnswer: '60 seconds' },
    { number: 3, id: 'q-3c3c3c3c3c3c3c3c', text: 'Warm the cache?', proposedAnswer: 'No' },
];
const ANSWERS = { 1: { choice: 'yes', text: '' }, 2: { choice: 'other', text: '300 seconds' }, 3: { choice: 'no', text: '' } };

test('confirming a changed record keeps answers only for unchanged questions', () => {
    const current = [
        SHOWN[0],
        { ...SHOWN[1], text: 'Which TTL, in minutes?' },
        { ...SHOWN[2], proposedAnswer: 'Yes' },
        { number: 4, id: 'q-4d4d4d4d4d4d4d4d', text: 'Log misses?', proposedAnswer: 'Yes' },
    ];
    assert.deepEqual(keptAnswers(ANSWERS, SHOWN, current), { 1: ANSWERS[1] });
});

test('a question that changed its ID or disappeared loses its answer', () => {
    assert.deepEqual(keptAnswers(ANSWERS, SHOWN, [{ ...SHOWN[0], id: 'q-9e9e9e9e9e9e9e9e' }, SHOWN[1]]), { 2: ANSWERS[2] });
    assert.deepEqual(keptAnswers(ANSWERS, SHOWN, SHOWN), ANSWERS, 'nothing changed: every answer stays');
    assert.deepEqual(keptAnswers({}, SHOWN, SHOWN), {});
    assert.deepEqual(keptAnswers(ANSWERS, null, SHOWN), {});
});
