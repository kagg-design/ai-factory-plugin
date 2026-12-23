import { Card, StatusBadge } from '../components/base.jsx';
import DecisionCard from '../components/DecisionCard.jsx';
import GapBanner from '../components/GapBanner.jsx';
import QuestionRecord from '../components/QuestionRecord.jsx';
import { factorySubtitle } from '../factories.js';
import { usePairing } from '../live.js';
import { paths } from '../routes.js';
import { operatorTypeLabel } from '../tasks.js';
import { FactoryName, StatusBanner } from './FactoryList.jsx';

const plural = (count, word) => `${count} ${word}${count === 1 ? '' : 's'}`;
// The inbox, or one task of it from ?task=<projectId>/<taskId>, through the shared route table.
export function inboxRoute(task) {
    const at = typeof task === 'string' ? task.indexOf('/') : -1;
    return at > 0 ? paths.inbox(task.slice(0, at), task.slice(at + 1)) : paths.inbox();
}

// A factory as a problem line names it: "Payments · billing-service".
const factoryLabel = (title, name) => {
    const subtitle = factorySubtitle({ title, name });
    return subtitle ? `${title} \u00B7 ${subtitle}` : title;
};

// An operator item shown as it is: what it waits on, why, and the command that settles it.
function AttentionItem({ item }) {
    return (
        <div className="space-y-1 p-4" data-testid="inbox-attention">
            <p className="flex flex-wrap items-center gap-2 text-sm">
                <StatusBadge status="paused" label={operatorTypeLabel(item.type)} />
                {item.since && <time className="text-xs text-muted-foreground" dateTime={item.since}>since {new Date(item.since).toLocaleString()}</time>}
            </p>
            {item.reason && <p className="break-words text-sm text-foreground">{item.reason}</p>}
            {item.command && <p className="text-xs text-muted-foreground">Run in PowerShell: <code className="break-all font-mono text-foreground">{item.command}</code></p>}
        </div>
    );
}

function TaskGroup({ group, from, onChanged, canWrite }) {
    return (
        <Card className="divide-y divide-border" data-testid="inbox-group">
            <header className="flex items-start gap-2 p-4">
                <div className="min-w-0 flex-1">
                    <h2 className="truncate font-semibold text-foreground">{group.title ?? group.taskId ?? 'The factory itself'}</h2>
                    <p className="truncate text-xs text-muted-foreground"><FactoryName project={{ projectId: group.projectId, title: group.factory, name: group.factoryName }} /> &middot; {group.taskId ?? 'no task'}</p>
                </div>
                {group.label && <StatusBadge status="paused" label={group.label} />}
            </header>
            {group.decision && (
                <div className="p-4">
                    <DecisionCard projectId={group.projectId} taskId={group.taskId} decision={group.decision} onDecided={onChanged} canWrite={canWrite} />
                </div>
            )}
            {group.records.map((record) => (
                <div key={record.id} className="p-4">
                    <QuestionRecord key={record.id} record={record} from={from} onAnswered={onChanged} canWrite={canWrite} />
                </div>
            ))}
            {(group.attention ?? []).map((item, index) => <AttentionItem key={index} item={item} />)}
            {group.taskId && (
                <div className="px-4 py-2">
                    <a href={paths.inbox(group.projectId, group.taskId)} className="text-xs font-medium text-primary underline-offset-2 hover:underline">Only this task</a>
                </div>
            )}
        </Card>
    );
}

// Every open operator question, every GO and MY CALL decision and every other
// operator item of this machine's factories, grouped by task and newest
// first, from the page's shared inbox read (useInbox in live.js).
export default function Inbox({ status, loadError, inbox: shared, task }) {
    const { value: inbox, error, reload: load } = shared ?? { value: null, error: null, reload: () => {} };

    const pairing = usePairing();
    const from = inboxRoute(task);
    const groups = (inbox?.groups ?? []).filter((group) => !task || group.key === task);
    return (
        <div className="space-y-4">
            <div className="flex items-baseline gap-2">
                <h1 className="flex-1 text-lg font-semibold text-foreground">Inbox</h1>
                {inbox && (
                    <span className="text-xs text-muted-foreground" data-testid="inbox-counts">
                        {inbox.counts.waiting ?? 0} waiting on you: {plural(inbox.counts.records, 'question record')} ({plural(inbox.counts.questions, 'question')}) &middot; {plural(inbox.counts.decisions, 'decision')} &middot; {plural(inbox.counts.other ?? 0, 'other item')}
                    </span>
                )}
            </div>
            <StatusBanner status={status} loadError={loadError} />
            {pairing === 'unpaired' && (
                <GapBanner tone="info" title="Read-only until this browser is paired" testId="inbox-unpaired">
                    Answers, GO and reject come only from a paired browser. On the laptop, run <code>factory console pair</code> in your own PowerShell for this browser, or <code>factory console pair --phone</code> for your phone, and open the link it prints here.
                </GapBanner>
            )}
            {inbox?.status?.error && !status?.error && <GapBanner tone="caution" title="Factory status could not be read">{inbox.status.error.message}</GapBanner>}
            {error && <GapBanner tone="danger" title="The inbox could not be read">{error}</GapBanner>}
            {inbox?.problems?.length > 0 && (
                <GapBanner tone="caution" title="Some factories' questions are not shown" items={inbox.problems.map((problem) => `${factoryLabel(problem.factory ?? problem.projectId, problem.factoryName)}: ${problem.message}`)} testId="inbox-problems" />
            )}
            {task && (
                <p className="text-sm text-muted-foreground">Showing task {task}. <a href={inboxRoute(null)} className="font-medium text-primary underline-offset-2 hover:underline">Show all</a></p>
            )}
            {!inbox && !error && <p className="text-sm text-muted-foreground">Reading questions...</p>}
            {inbox && groups.length === 0 && <p className="text-sm text-muted-foreground">Nothing is waiting on you.</p>}
            {groups.map((group) => <TaskGroup key={group.key} group={group} from={from} onChanged={load} canWrite={pairing === 'paired'} />)}
        </div>
    );
}
