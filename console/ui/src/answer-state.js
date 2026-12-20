// The answers a question record form keeps when the operator confirms having
// read a record that changed after it was shown. An answer stays only for a
// question whose number, ID, text and proposed answer are all unchanged: an
// answer given to other words must be given again. No JSX, so the Node tests
// import it directly.

// One line of plain text, as the answer endpoint accepts it (server/answers.js):
// controls and line or paragraph separators become a space; format,
// private-use, unassigned and lone surrogate characters, which show nothing,
// are removed.
export const oneLine = (value) => value.replace(/[\p{Cc}\p{Zl}\p{Zp}]+/gu, ' ').replace(/[\p{Cf}\p{Co}\p{Cn}\p{Cs}]+/gu, '');

const sameQuestion =(before, after) => Boolean(before && after) && (before.id ?? null) === (after.id ?? null) &&
    before.text === after.text && before.proposedAnswer === after.proposedAnswer;

// answers: { [number]: { choice, text } }; shown and current: the record's questions.
export function keptAnswers(answers, shown, current) {
    const before = new Map((shown ?? []).map((question) => [question.number, question]));
    const after = new Map((current ?? []).map((question) => [question.number, question]));
    return Object.fromEntries(Object.entries(answers ?? {}).filter(([number]) => sameQuestion(before.get(Number(number)), after.get(Number(number)))));
}
