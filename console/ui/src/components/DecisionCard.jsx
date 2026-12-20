import { useEffect, useState } from 'react';
import { getJson, postJson } from '../live.js';
import { PrimaryButton, SecondaryButton } from './base.jsx';
import GapBanner from './GapBanner.jsx';
import { oneLine } from '../answer-state.js';

function Detail({ label, children }) {
    if (!children || (Array.isArray(children) && children.length === 0)) return null;
    return (
        <div>
            <dt className="text-xs font-semibold uppercase tracking-wide text-muted-foreground">{label}</dt>
            <dd className="mt-0.5 break-words text-sm text-foreground">{children}</dd>
        </div>
    );
}

// A task waiting for GO or MY CALL: what the factory knows about it, and the
// existing decision commands behind a confirmation. A reject keeps the task's
// artifacts (factory reject -Keep); discarding them stays in the factory.
// canWrite: this browser is paired; until then GO and Reject are disabled.
export default function DecisionCard({ projectId, taskId, decision, onDecided, canWrite = false }) {
    const [details, setDetails] = useState(null);
    const [detailsError, setDetailsError] = useState(null);
    const [confirm, setConfirm] = useState(null);
    const [reason, setReason] = useState('');
    const [sending, setSending] = useState(false);
    const [error, setError] = useState(null);
    const [output, setOutput] = useState(null);
    const [running, setRunning] = useState(null);
    const base = `/api/factories/${encodeURIComponent(projectId)}/tasks/${encodeURIComponent(taskId)}/decision`;

    useEffect(() => {
        setDetails(null);
        getJson(base).then((value) => { setDetails(value); setDetailsError(value.error?.message ?? null); }, (failure) => setDetailsError(failure.message));
    }, [base, decision.version]);

    async function decide() {
        setSending(true);
        setError(null);
        try {
            const body = confirm === 'go' ? { decision: 'go', expectedVersion: decision.version } : { decision: 'reject', reason: reason.trim(), expectedVersion: decision.version };
            const result = await postJson(base, body);
            setConfirm(null);
            // The command outlived the console's wait; the inbox updates when it ends.
            if (result?.running) return setRunning(result.message);
            setOutput(result.result?.output ?? '');
            onDecided?.(result);
        } catch (failure) {
            setError(failure.message);
        } finally {
            setSending(false);
        }
    }

    const found = details?.details;
    const title = decision.kind === 'my-call' ? 'MY CALL' : 'GO';
    return (
        <div className="space-y-3" data-testid="decision">
            {decision.stateText && <p className="text-sm text-muted-foreground">{decision.stateText}</p>}
            {decision.reason && <p className="break-words text-sm text-foreground">{decision.reason}</p>}
            <dl className="space-y-2">
                <Detail label="Plan">{[found?.planSummary, found?.planApproach].filter(Boolean).join(' ')}</Detail>
                <Detail label="Review">{[found?.review, found?.reviewSummary].filter(Boolean).join(': ')}</Detail>
                <Detail label="My Call">{found?.myCall}</Detail>
                <Detail label="Risks">{found?.risks?.length > 0 && <ul className="list-disc space-y-0.5 ps-4">{found.risks.map((risk, index) => <li key={index}>{risk}</li>)}</ul>}</Detail>
                <Detail label="Rollback">{found?.rollback?.join(' ')}</Detail>
            </dl>
            {found && !found.rollback?.length && <p className="text-xs text-muted-foreground">The factory recorded no rollback for this task.</p>}
            {!details && !detailsError && <p className="text-xs text-muted-foreground">Reading the plan and review...</p>}
            {detailsError && <GapBanner tone="caution" title="Plan and review could not be read">{detailsError}</GapBanner>}
            {output !== null && <pre className="overflow-x-auto whitespace-pre-wrap rounded-md bg-muted p-3 text-xs text-foreground">{output || 'Done.'}</pre>}
            {error && <GapBanner tone="danger" title="The decision was not made">{error}</GapBanner>}
            {running && <GapBanner tone="info" title="Still running">{running}</GapBanner>}
            {decision.actions.length === 0 && (
                <GapBanner tone="info" title="Decide in the factory">{decision.command ? `Run: ${decision.command}` : 'This console cannot run the decision for this factory.'}</GapBanner>
            )}
            {decision.actions.length > 0 && !confirm && output === null && !running && (
                <div className="grid grid-cols-2 gap-2 sm:flex">
                    <PrimaryButton onClick={() => setConfirm('go')} disabled={!canWrite} className="min-h-[44px] justify-center">{title === 'MY CALL' ? 'Approve (GO)' : 'GO'}</PrimaryButton>
                    <SecondaryButton onClick={() => setConfirm('reject')} disabled={!canWrite} className="min-h-[44px] justify-center">Reject</SecondaryButton>
                </div>
            )}
            {confirm && (
                <div className="space-y-2 rounded-md border border-border p-3">
                    <p className="text-sm text-foreground">
                        {confirm === 'go'
                            ? `Approve task ${taskId}? factory go approves its reviewed commit and lets the factory publish it.`
                            : `Reject task ${taskId}? factory reject -Keep stops it and keeps its worktree and branch.`}
                    </p>
                    {confirm === 'reject' && (
                        <input type="text" value={reason} maxLength={2000} disabled={sending} placeholder="Reason (optional)" autoComplete="off"
                            onChange={(event) => setReason(oneLine(event.target.value))}
                            className="block w-full rounded-md border-input bg-background text-sm text-foreground shadow-xs focus:border-primary focus:ring-primary" />
                    )}
                    <div className="grid grid-cols-2 gap-2 sm:flex">
                        <PrimaryButton onClick={decide} disabled={sending || !canWrite} className="min-h-[44px] justify-center">{sending ? 'Running...' : confirm === 'go' ? 'Confirm GO' : 'Confirm reject'}</PrimaryButton>
                        <SecondaryButton onClick={() => setConfirm(null)} disabled={sending} className="min-h-[44px] justify-center">Cancel</SecondaryButton>
                    </div>
                </div>
            )}
        </div>
    );
}
