// Checks over the console's two write requests: an answer to an open question
// record (docs/dev/FACTORY-QUESTION-RECORDS.md) and a GO or reject decision.
// Each check returns { ok: true, ... } or { ok: false, status, kind, message };
// nothing here runs a command.

export const WRITE_BODY_LIMIT = 16 * 1024;
export const TEXT_LIMIT = 2000;
export const CHOICES = Object.freeze(['yes', 'no', 'other']);
export const DECISIONS = Object.freeze(['go', 'reject']);

const RECORD_ID = /^qr-[0-9a-f]{16}$/;
// Controls (Cc), every format character (Cf: zero-width, bidirectional, soft
// hyphen, word joiner, the Unicode Tags U+E0000-E007F, interlinear
// annotation), the line and paragraph separators (Zl, Zp), private-use (Co),
// unassigned (Cn) and lone surrogates (Cs). They can hide text that a worker
// model reads but the operator does not see: answer text is one plain line,
// so these are refused, not stripped. The ordinary space is Zs and stays.
// The UI's oneLine (ui/src/answer-state.js) and the CLI's
// Assert-FactoryQuestionText apply the same classes.
const CONTROL = /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\p{Co}\p{Cn}\p{Cs}]/u;

export function isRecordId(value) {
    return typeof value === 'string' && RECORD_ID.test(value);
}

const refuse = (kind, message, status = 400) => ({ ok: false, status, kind, message });

// Optional free text: absent or empty is '', otherwise 1-2000 characters without controls.
function checkText(value, what, required) {
    if (value === undefined || value === null) value = '';
    if (typeof value !== 'string') return refuse('text', `${what} must be a string.`);
    const text = value.trim();
    if (!text) return required ? refuse('text', `${what} needs text.`) : { ok: true, text: '' };
    if (text.length > TEXT_LIMIT) return refuse('text', `${what} is longer than ${TEXT_LIMIT} characters.`);
    if (CONTROL.test(text)) return refuse('text', `${what} contains a control character; use one line of plain text.`);
    return { ok: true, text };
}

function isPlainObject(value) {
    return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function checkExpected(body) {
    const expected = body.expectedVersion;
    if (typeof expected !== 'string' || !expected || expected.length > 64) {
        return refuse('expected', 'expectedVersion must name the version of the item that was shown (its version field in the inbox).');
    }
    return null;
}

// body: { answers: [{ number, choice, text? }], note?, expectedVersion }.
// Every question of the open record is answered exactly once.
export function checkAnswerBody(body, record) {
    if (!isPlainObject(body)) return refuse('body', 'The request body must be a JSON object.');
    const unknown = Object.keys(body).filter((key) => !['answers', 'note', 'expectedVersion'].includes(key));
    if (unknown.length) return refuse('body', `Unknown field ${unknown.map((key) => JSON.stringify(key)).join(', ')}.`);
    const expected = checkExpected(body);
    if (expected) return expected;
    if (!Array.isArray(body.answers) || body.answers.length === 0) return refuse('answers', 'answers must list one answer per question.');
    const numbers = new Set((record?.questions ?? []).map((question) => question?.number));
    const answers = [];
    const seen = new Set();
    for (const answer of body.answers) {
        if (!isPlainObject(answer)) return refuse('answers', 'Each answer must be an object with number and choice.');
        const { number, choice } = answer;
        if (!Number.isInteger(number) || number < 1 || number > 99) return refuse('question-number', 'A question number must be an integer from 1 to 99.');
        if (!numbers.has(number)) return refuse('question-number', `The record has no question ${number}.`);
        if (seen.has(number)) return refuse('question-number', `Question ${number} is answered twice.`);
        seen.add(number);
        if (!CHOICES.includes(choice)) return refuse('choice', `The answer to question ${number} must be yes, no or other.`);
        let text = '';
        if (choice === 'other') {
            const checked = checkText(answer.text, `The Other answer to question ${number}`, true);
            if (!checked.ok) return checked;
            text = checked.text;
        } else if (answer.text !== undefined && answer.text !== null && answer.text !== '') {
            return refuse('choice', `Question ${number}: only an Other answer carries text.`);
        }
        answers.push({ number, choice, text });
    }
    const missing = [...numbers].filter((number) => !seen.has(number)).sort((a, b) => a - b);
    if (missing.length) return refuse('question-number', `Answer every question: missing ${missing.join(', ')}.`);
    const note = checkText(body.note, 'The overall note', false);
    if (!note.ok) return note;
    answers.sort((a, b) => a.number - b.number);
    return { ok: true, answers, note: note.text, expectedVersion: body.expectedVersion };
}

// body: { decision: 'go' | 'reject', reason?, expectedVersion }.
export function checkDecisionBody(body) {
    if (!isPlainObject(body)) return refuse('body', 'The request body must be a JSON object.');
    const unknown = Object.keys(body).filter((key) => !['decision', 'reason', 'expectedVersion'].includes(key));
    if (unknown.length) return refuse('body', `Unknown field ${unknown.map((key) => JSON.stringify(key)).join(', ')}.`);
    const expected = checkExpected(body);
    if (expected) return expected;
    if (!DECISIONS.includes(body.decision)) return refuse('decision', 'decision must be go or reject.');
    const reason = checkText(body.reason, 'The reason', false);
    if (!reason.ok) return reason;
    if (body.decision === 'go' && reason.text) return refuse('decision', 'GO takes no reason.');
    return { ok: true, decision: body.decision, reason: reason.text, expectedVersion: body.expectedVersion };
}

// The status document marks these stages as the operator's GO or MY CALL decision.
export function isDecisionTask(task) {
    return task?.waitingOn === 'go' || task?.waitingOn === 'my-call';
}

// What a decision was shown for: a GO must approve the stage the operator saw.
export function decisionVersion(task) {
    return `${task?.stage ?? ''}@${task?.updatedAt ?? ''}`;
}
