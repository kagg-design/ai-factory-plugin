import { useState } from 'react';
import { keptAnswers, oneLine } from '../answer-state.js';
import { getJson, postJson } from '../live.js';
import { paths } from '../routes.js';
import { PrimaryButton, SecondaryButton, StatusBadge } from './base.jsx';
import GapBanner from './GapBanner.jsx';

const CHOICES = [['yes', 'Yes'], ['no', 'No'], ['other', 'Other']];
const LIMIT = 2000;

// The conversation screen honors `from` for its back link; without an anchor it opens at the latest message.
function ConversationLink({ record, from }) {
    const plain = paths.conversation(record.projectId, record.taskId, { from });
    const open = async (event) => {
        event.preventDefault();
        const found = await getJson(`/api/factories/${encodeURIComponent(record.projectId)}/questions/${encodeURIComponent(record.id)}/anchor`).catch(() => null);
        window.location.hash = paths.conversation(record.projectId, record.taskId, { anchor: found?.anchor ?? null, from });
    };
    return <a href={plain} onClick={open} className="text-xs font-medium text-primary underline-offset-2 hover:underline">Open in conversation</a>;
}

function previousText(previous) {
    if (!previous) return '';
    const choice = previous.choice === 'other' ? `Other: ${previous.text}` : previous.choice === 'yes' ? 'Yes' : previous.choice === 'no' ? 'No' : 'unknown';
    return `Answered before in attempt ${previous.attempt}: ${choice}.`;
}

function Question({ question, answer, onChange, disabled, record, from }) {
    const choice = answer?.choice ?? null;
    return (
        <li className="space-y-2 py-3 first:pt-0 last:pb-0" data-testid="question">
            <p className="font-medium text-foreground"><span className="text-muted-foreground">{question.number}.</span> {question.text}</p>
            <p className="text-sm"><span className="text-muted-foreground">Proposed:</span> {question.proposedAnswer}</p>
            {question.answeredBefore && <p className="text-xs text-muted-foreground">{previousText(question.previousAnswer)} The proposal is that answer.</p>}
            <div role="group" aria-label={`Answer to question ${question.number}`} className="grid grid-cols-3 gap-2">
                {CHOICES.map(([value, label]) => (
                    <button key={value} type="button" disabled={disabled} aria-pressed={choice === value} onClick={() => onChange({ choice: value, text: answer?.text ?? '' })}
                        className={`min-h-[44px] rounded-md border text-sm font-semibold transition focus:outline-none focus-visible:ring-2 focus-visible:ring-primary disabled:opacity-50 ${choice === value ? 'border-transparent bg-primary text-primary-foreground' : 'border-input bg-background text-foreground hover:bg-muted'}`}>
                        {label}
                    </button>
                ))}
            </div>
            {choice === 'other' && (
                <label className="block">
                    <span className="sr-only">Your answer to question {question.number}</span>
                    <input type="text" value={answer.text} maxLength={LIMIT} disabled={disabled} placeholder="Your answer" autoComplete="off"
                        onChange={(event) => onChange({ choice: 'other', text: oneLine(event.target.value) })}
                        className="block w-full rounded-md border-input bg-background text-sm text-foreground shadow-xs focus:border-primary focus:ring-primary" />
                </label>
            )}
            <ConversationLink record={record} from={from} />
        </li>
    );
}

// One open record. Nothing is chosen for the operator: every answer, also the
// proposed one, takes a tap, and a record that requires a human says so.
// canWrite: this browser is paired; until then the record is shown read-only.
export default function QuestionRecord({ record, from, onAnswered, canWrite = false }) {
    const [answers, setAnswers] = useState({});
    const [note, setNote] = useState('');
    // The version and questions the operator last read.
    const [shown, setShown] = useState({ version: record.version, questions: record.questions });
    const [sending, setSending] = useState(false);
    const [error, setError] = useState(null);
    // The factory command outlived the console's wait: it may still deliver the answer.
    const [running, setRunning] = useState(null);
    const changed = record.version !== shown.version;
    const confirmRead = () => {
        setAnswers((current) => keptAnswers(current, shown.questions, record.questions));
        setShown({ version: record.version, questions: record.questions });
    };
    const complete = record.questions.every((question) => {
        const answer = answers[question.number];
        return answer?.choice && (answer.choice !== 'other' || answer.text.trim());
    });
    const blocked = record.answerable === false;

    async function submit(event) {
        event.preventDefault();
        setSending(true);
        setError(null);
        try {
            const body = {
                answers: record.questions.map((question) => {
                    const answer = answers[question.number];
                    return answer.choice === 'other' ? { number: question.number, choice: 'other', text: answer.text.trim() } : { number: question.number, choice: answer.choice };
                }),
                note: note.trim(), expectedVersion: shown.version,
            };
            const result = await postJson(`/api/factories/${encodeURIComponent(record.projectId)}/questions/${encodeURIComponent(record.id)}/answer`, body);
            if (result?.running) setRunning(result.message);
            else onAnswered?.(result);
        } catch (failure) {
            setError(failure.message);
        } finally {
            setSending(false);
        }
    }

    return (
        <form onSubmit={submit} className="space-y-3" data-testid="question-record">
            <div className="flex flex-wrap items-center gap-2 text-xs text-muted-foreground">
                <span>Attempt {record.attempt}</span>
                <span aria-hidden="true">&middot;</span>
                <span>{record.source}</span>
                {record.requiresHuman && <StatusBadge status="paused" label="Needs your own answer" />}
            </div>
            {record.context && <p className="text-sm text-foreground">{record.context}</p>}
            {record.requiresHuman && <p className="text-xs text-muted-foreground">Only your own answer counts here: nothing is answered for you.</p>}
            {blocked && <GapBanner tone="caution" title="Not answerable now">{record.blocker}</GapBanner>}
            {changed && (
                <GapBanner tone="caution" title="The questions changed after they were shown">
                    Read them again, then <button type="button" className="font-semibold underline" onClick={confirmRead}>confirm you have read them</button>.
                    Answers to questions whose text changed are cleared.
                </GapBanner>
            )}
            <ol className="divide-y divide-border">
                {record.questions.map((question) => (
                    <Question key={question.id ?? question.number} question={question} answer={answers[question.number]} disabled={sending || blocked} record={record} from={from}
                        onChange={(answer) => setAnswers((current) => ({ ...current, [question.number]: answer }))} />
                ))}
            </ol>
            <label className="block space-y-1">
                <span className="text-xs font-semibold uppercase tracking-wide text-muted-foreground">Overall note (optional)</span>
                <input type="text" value={note} maxLength={LIMIT} disabled={sending || blocked} autoComplete="off" onChange={(event) => setNote(oneLine(event.target.value))}
                    className="block w-full rounded-md border-input bg-background text-sm text-foreground shadow-xs focus:border-primary focus:ring-primary" />
            </label>
            {error && <GapBanner tone="danger" title="The answer was not sent">{error}</GapBanner>}
            {running && <GapBanner tone="info" title="Still running">{running}</GapBanner>}
            <div className="flex flex-wrap gap-2">
                <PrimaryButton type="submit" disabled={!canWrite || !complete || sending || blocked || changed || Boolean(running)} className="min-h-[44px] flex-1 justify-center sm:flex-none">
                    {sending ? 'Sending...' : 'Send answers'}
                </PrimaryButton>
                {Object.keys(answers).length > 0 && !sending && <SecondaryButton onClick={() => { setAnswers({}); setNote(''); }} className="min-h-[44px]">Clear</SecondaryButton>}
            </div>
        </form>
    );
}
