import assert from 'node:assert/strict';
import test from 'node:test';
import { checkAnswerBody, checkDecisionBody, decisionVersion, isDecisionTask, isRecordId } from '../server/answers.js';
import { oneLine } from '../ui/src/answer-state.js';

const RECORD = { id: 'qr-0123456789abcdef', updatedAt: 'v1', questions: [{ number: 1 }, { number: 2 }] };
const body = (answers, extra = {}) => ({ answers, expectedVersion: 'v1', ...extra });

test('a record ID is qr- and 16 lower-case hex characters', () => {
    assert.equal(isRecordId('qr-0123456789abcdef'), true);
    for (const bad of ['qr-0123456789ABCDEF', 'qr-0123456789abcde', 'qr-0123456789abcdef0', '-Command', 'qr-0123456789abcdeg', '', null, 7]) {
        assert.equal(isRecordId(bad), false, JSON.stringify(bad));
    }
});

test('an answer to every question passes, sorted by number, with trimmed text', () => {
    const checked = checkAnswerBody(body([{ number: 2, choice: 'other', text: '  300 seconds ' }, { number: 1, choice: 'yes' }], { note: ' Keep it simple. ' }), RECORD);
    assert.deepEqual(checked, { ok: true, answers: [{ number: 1, choice: 'yes', text: '' }, { number: 2, choice: 'other', text: '300 seconds' }], note: 'Keep it simple.', expectedVersion: 'v1' });
});

test('every bad answer is refused with 400 and its kind', () => {
    const cases = [
        [null, 'body'], [[], 'body'], ['text', 'body'],
        [body([{ number: 1, choice: 'yes' }, { number: 2, choice: 'no' }], { extra: 1 }), 'body'],
        [{ answers: [{ number: 1, choice: 'yes' }, { number: 2, choice: 'no' }] }, 'expected'],
        [body([]), 'answers'], [body('yes'), 'answers'], [body([7]), 'answers'],
        [body([{ number: '1', choice: 'yes' }]), 'question-number'],
        [body([{ number: 3, choice: 'yes' }]), 'question-number'],
        [body([{ number: 1.5, choice: 'yes' }]), 'question-number'],
        [body([{ number: 1, choice: 'yes' }, { number: 1, choice: 'no' }]), 'question-number'],
        [body([{ number: 1, choice: 'yes' }]), 'question-number'],
        [body([{ number: 1, choice: 'maybe' }, { number: 2, choice: 'no' }]), 'choice'],
        [body([{ number: 1, choice: 'YES' }, { number: 2, choice: 'no' }]), 'choice'],
        [body([{ number: 1, choice: 'yes', text: 'why' }, { number: 2, choice: 'no' }]), 'choice'],
        [body([{ number: 1, choice: 'other' }, { number: 2, choice: 'no' }]), 'text'],
        [body([{ number: 1, choice: 'other', text: '   ' }, { number: 2, choice: 'no' }]), 'text'],
        [body([{ number: 1, choice: 'other', text: 'x'.repeat(2001) }, { number: 2, choice: 'no' }]), 'text'],
        [body([{ number: 1, choice: 'other', text: 'two\nlines' }, { number: 2, choice: 'no' }]), 'text'],
        [body([{ number: 1, choice: 'other', text: 'bell\u0007' }, { number: 2, choice: 'no' }]), 'text'],
        [body([{ number: 1, choice: 'other', text: 'sep\u2028x' }, { number: 2, choice: 'no' }]), 'text'],
        [body([{ number: 1, choice: 'other', text: 5 }, { number: 2, choice: 'no' }]), 'text'],
        [body([{ number: 1, choice: 'yes' }, { number: 2, choice: 'no' }], { note: 'x'.repeat(2001) }), 'text'],
        [body([{ number: 1, choice: 'yes' }, { number: 2, choice: 'no' }], { note: 'tab\there' }), 'text'],
    ];
    for (const [input, kind] of cases) {
        const checked = checkAnswerBody(input, RECORD);
        assert.equal(checked.ok, false, JSON.stringify(input));
        assert.equal(checked.status, 400);
        assert.equal(checked.kind, kind, `${JSON.stringify(input)}: ${checked.message}`);
    }
    assert.equal(checkAnswerBody(body([{ number: 1, choice: 'other', text: 'x'.repeat(2000) }, { number: 2, choice: 'no' }]), RECORD).ok, true, '2000 characters are allowed');
});

test('zero-width and bidirectional formatting characters are refused in every text', () => {
    const invisible = [0x200b, 0x200c, 0x200d, 0x200e, 0x200f, 0x202a, 0x202b, 0x202c, 0x202d, 0x202e, 0x2066, 0x2067, 0x2068, 0x2069, 0xfeff].map((code) => String.fromCodePoint(code));
    for (const character of invisible) {
        const text = `yes${character}no`;
        const other = checkAnswerBody(body([{ number: 1, choice: 'other', text }, { number: 2, choice: 'no' }]), RECORD);
        const note = checkAnswerBody(body([{ number: 1, choice: 'yes' }, { number: 2, choice: 'no' }], { note: text }), RECORD);
        const reason = checkDecisionBody({ decision: 'reject', reason: text, expectedVersion: 'v' });
        for (const checked of [other, note, reason]) assert.equal(checked.kind, 'text', `U+${character.codePointAt(0).toString(16)}`);
    }
    assert.equal(checkAnswerBody(body([{ number: 1, choice: 'other', text: 'Gr\u00fc\u00dfe, \u6771\u4eac \u2013 ok' }, { number: 2, choice: 'no' }]), RECORD).ok, true, 'visible non-ASCII text is fine');
});

// Unicode Tags, the word joiner, soft hyphen, Mongolian vowel separator,
// interlinear annotation, Arabic letter mark, private use, unassigned and a lone surrogate.
const HIDDEN = ['\u{e0041}', '\u{e0001}', '\u{e007f}', '\u2060', '\u00ad', '\u180e', '\ufff9', '\u061c', '\ue000', '\u{f0000}', '\u{e0080}', '\ud800'];

test('every format, private-use, unassigned and surrogate character is refused in every text', () => {
    for (const character of HIDDEN) {
        const text = `yes${character}no`;
        const other = checkAnswerBody(body([{ number: 1, choice: 'other', text }, { number: 2, choice: 'no' }]), RECORD);
        const note = checkAnswerBody(body([{ number: 1, choice: 'yes' }, { number: 2, choice: 'no' }], { note: text }), RECORD);
        const reason = checkDecisionBody({ decision: 'reject', reason: text, expectedVersion: 'v' });
        for (const checked of [other, note, reason]) assert.equal(checked.kind, 'text', `U+${character.codePointAt(0).toString(16)}`);
    }
    assert.equal(checkAnswerBody(body([{ number: 1, choice: 'other', text: 'ok \u{1f600} \u00a0 x' }, { number: 2, choice: 'no' }]), RECORD).ok, true, 'emoji and a no-break space are visible');
});

test('the form keeps one visible line: separators become a space, hidden characters go', () => {
    assert.equal(oneLine('a\nb\tc\u2028d\u0085e'), 'a b c d e');
    assert.equal(oneLine(`ignore${HIDDEN.join('')}d`), 'ignored');
    assert.equal(oneLine('Gr\u00fc\u00dfe \u{1f600}'), 'Gr\u00fc\u00dfe \u{1f600}');
    for (const character of HIDDEN) {
        const cleaned = oneLine(`yes${character}no`);
        assert.equal(checkAnswerBody(body([{ number: 1, choice: 'other', text: cleaned }, { number: 2, choice: 'no' }]), RECORD).ok, true, `U+${character.codePointAt(0).toString(16)}`);
    }
});

test('a decision is go or reject; only a reject carries a reason', () => {
    assert.deepEqual(checkDecisionBody({ decision: 'go', expectedVersion: 'v' }), { ok: true, decision: 'go', reason: '', expectedVersion: 'v' });
    assert.deepEqual(checkDecisionBody({ decision: 'reject', reason: ' Not now ', expectedVersion: 'v' }), { ok: true, decision: 'reject', reason: 'Not now', expectedVersion: 'v' });
    for (const input of [{ decision: 'merge', expectedVersion: 'v' }, { decision: 'go' }, { decision: 'go', reason: 'x', expectedVersion: 'v' },
        { decision: 'reject', reason: 'a\nb', expectedVersion: 'v' }, { decision: 'go', expectedVersion: 'v', force: true }, []]) {
        assert.equal(checkDecisionBody(input).ok, false, JSON.stringify(input));
    }
});

test('GO and MY CALL come from the status document waitingOn', () => {
    assert.equal(isDecisionTask({ waitingOn: 'go' }), true);
    assert.equal(isDecisionTask({ waitingOn: 'my-call' }), true);
    assert.equal(isDecisionTask({ waitingOn: 'merge-gate' }), false);
    assert.equal(decisionVersion({ stage: 'my-call', updatedAt: '2026-12-17T15:00:00Z' }), 'my-call@2026-12-17T15:00:00Z');
    assert.equal(decisionVersion({ stage: 'awaiting-approval', updatedAt: null }), 'awaiting-approval@');
});
