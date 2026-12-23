import { useCallback, useEffect, useState } from 'react';
import { Card, SecondaryButton, Stat } from '../components/base.jsx';
import GapBanner from '../components/GapBanner.jsx';
import { getJson } from '../live.js';
import { localDateTime } from '../tasks.js';
import { FactoryName, StatusBanner } from './FactoryList.jsx';

// Metrics computed only from each factory's event log (docs/dev/FACTORY-METRICS.md):
// the current week per factory and in total against the fixed board baseline, and a
// per-factory drill-down by week. Every event log gap is listed next to the measures
// of the weeks it can affect.

const WEEK_CHOICES = [4, 8, 12, 26];

const hours = (value) => (value === null || value === undefined ? 'n/a' : `${Number(value.toFixed(2))} h`);
const share = (value) => (value === null || value === undefined ? 'n/a' : `${Math.round(value * 1000) / 10}%`);
const day = (iso) => new Date(iso).toLocaleDateString(undefined, { timeZone: 'UTC', weekday: 'short', day: 'numeric', month: 'short', year: 'numeric' });

function Duration({ value }) {
    const left = value.excluded ? `, ${value.excluded} left out` : '';
    return <>median {hours(value.medianHours)} · {share(value.within24h)} within 24 h <span className="text-muted-foreground">(n={value.count}{left})</span></>;
}

function Row({ label, children, hint }) {
    return (
        <div className="grid grid-cols-1 gap-0.5 py-2 sm:grid-cols-[13rem_1fr] sm:gap-3">
            <dt className="text-xs font-medium text-muted-foreground sm:text-sm">{label}</dt>
            <dd className="min-w-0 text-sm text-foreground">
                {children}
                {hint && <div className="text-xs text-muted-foreground">{hint}</div>}
            </dd>
        </div>
    );
}

function GapList({ gaps }) {
    if (gaps.length === 0) return null;
    return <GapBanner tone="caution" title={`Event log gaps affect these measures (${gaps.length})`} items={gaps.map((gap) => `${gap.projectId ? `${gap.projectId}: ` : ''}${gap.message}`)} testId="metrics-gaps" />;
}

const isQuiet = (measures) => measures && measures.tasksDone === 0 && measures.failures.events === 0;

// The measures of one week, with the gaps that can affect them right below.
export function MeasureList({ measures, gaps = [], baseline = null, testId }) {
    const gapBanner = <GapList gaps={gaps} />;
    if (!measures) {
        return <div className="space-y-2">{gaps.length ? gapBanner : <p className="text-sm text-muted-foreground">No measures.</p>}</div>;
    }
    const wait = measures.operatorWait;
    const without = measures.doneWithoutOperatorInput;
    const reference = baseline?.groups?.map((group) => `${group.label}: ${hours(group.medianHours)} · ${share(group.within24h)}`).join('; ');
    return (
        <div className="space-y-2" data-testid={testId}>
            <dl className="divide-y divide-border">
                <Row label="Tasks done">{measures.tasksDone}</Row>
                <Row label="Creation to done" hint={reference && `Baseline ${reference}`}><Duration value={measures.creationToDone} /></Row>
                <Row label="Pickup to done"><Duration value={measures.pickupToDone} /></Row>
                <Row label="Waiting for the operator" hint={`total ${hours(wait.totalHours)}: question ${hours(wait.byKind.question)}, input ${hours(wait.byKind.input)}, held ${hours(wait.byKind.held)}, GO or MY CALL ${hours(wait.byKind.go)}`}>
                    <Duration value={wait} />
                </Row>
                <Row label="Done without operator input">
                    {without.count}/{without.of} ({share(without.share)}){without.excluded ? <span className="text-muted-foreground"> · {without.excluded} left out</span> : null}
                </Row>
                <Row label="Failures">{measures.failures.events} <span className="text-muted-foreground">({measures.failures.tasks} task{measures.failures.tasks === 1 ? '' : 's'})</span></Row>
                <Row label="Escaped defects"><span className="text-muted-foreground" data-testid="escaped-defects">not recorded</span></Row>
            </dl>
            {gapBanner}
        </div>
    );
}

// One factory's current week in a few figures; its weeks have the full list.
function Summary({ measures, gaps }) {
    if (!measures) return <MeasureList measures={null} gaps={gaps} />;
    const wait = measures.operatorWait;
    return (
        <div className="space-y-3">
            <div className="grid grid-cols-2 gap-3 sm:grid-cols-4">
                <Stat label="Tasks done" value={measures.tasksDone} />
                <Stat label="Creation to done, median" value={hours(measures.creationToDone.medianHours)} />
                <Stat label="Within 24 h" value={share(measures.creationToDone.within24h)} />
                <Stat label="Operator wait, median" value={hours(wait.medianHours)} />
                <Stat label="Without operator input" value={share(measures.doneWithoutOperatorInput.share)} />
                <Stat label="Pickup to done, median" value={hours(measures.pickupToDone.medianHours)} />
                <Stat label="Failures" value={measures.failures.events} tone={measures.failures.events ? 'text-danger' : 'text-foreground'} />
                <Stat label="Escaped defects" value="not recorded" tone="text-muted-foreground" />
            </div>
            <GapList gaps={gaps} />
        </div>
    );
}

const gapsOf = (ids, list) => ids.map((id) => list.find((gap) => gap.id === id) ?? { id, message: id });

function Baseline({ baseline }) {
    return (
        <Card className="space-y-2 p-4" data-testid="metrics-baseline">
            <h2 className="font-semibold">Baseline</h2>
            <p className="text-sm text-muted-foreground">{baseline.source}, {baseline.period.start} to {baseline.period.end}, {baseline.measure}. Fixed reference values.</p>
            <ul className="space-y-1 text-sm">
                {baseline.groups.map((group) => (
                    <li key={group.key}><span className="font-medium">{group.label}</span>: {group.tickets} tickets, median {hours(group.medianHours)}, {share(group.within24h)} within 24 h</li>
                ))}
            </ul>
            <p className="text-xs text-muted-foreground">{baseline.note}</p>
        </Card>
    );
}

function Definitions({ definitions }) {
    return (
        <Card as="details" className="p-4 text-sm">
            <summary className="cursor-pointer font-semibold">How these are measured</summary>
            <ul className="mt-2 list-disc space-y-1 ps-4 text-muted-foreground">
                {Object.entries(definitions).filter(([key]) => key !== 'creation').map(([key, text]) => <li key={key}>{text}</li>)}
            </ul>
        </Card>
    );
}

function CurrentWeek({ report, onOpen }) {
    const current = (weeks) => weeks[weeks.length - 1];
    const week = current(report.total.weeks);
    return (
        <>
            <Card className="space-y-2 p-4" data-testid="metrics-total">
                <h2 className="font-semibold">All factories, week of {day(week.start)} (UTC)</h2>
                <MeasureList measures={week.measures} baseline={report.baseline} gaps={gapsOf(week.gaps, report.total.gaps)} />
            </Card>
            {report.factories.map((factory) => {
                const own = current(factory.weeks);
                return (
                    <Card key={factory.projectId} className="space-y-2 p-4" data-testid="metrics-factory">
                        <div className="flex items-center gap-2">
                            <h2 className="min-w-0 flex-1 truncate font-semibold"><FactoryName project={factory} /></h2>
                            <SecondaryButton onClick={() => onOpen(factory.projectId)}>By week</SecondaryButton>
                        </div>
                        <Summary measures={own.measures} gaps={gapsOf(own.gaps, factory.gaps)} />
                    </Card>
                );
            })}
        </>
    );
}

function FactoryWeeks({ factory, baseline }) {
    return (
        <>
            <h2 className="text-lg font-semibold"><FactoryName project={factory} />, by week (UTC)</h2>
            {factory.read && <p className="text-xs text-muted-foreground">{factory.read.events} events read{factory.read.complete ? '' : ', read incomplete'}.</p>}
            {[...factory.weeks].reverse().map((week) => (
                <Card key={week.start} className="space-y-2 p-4" data-testid="metrics-week">
                    <h3 className="font-semibold">Week of {day(week.start)}{week.current ? ' (current)' : ''}</h3>
                    {isQuiet(week.measures)
                        ? <><p className="text-sm text-muted-foreground">No task done and no failure.</p><GapList gaps={gapsOf(week.gaps, factory.gaps)} /></>
                        : <MeasureList measures={week.measures} baseline={week.current ? baseline : null} gaps={gapsOf(week.gaps, factory.gaps)} />}
                </Card>
            ))}
        </>
    );
}

export default function Metrics({ projectId, status, onOpen, onBack }) {
    const [weeks, setWeeks] = useState(8);
    const [result, setResult] = useState(null);
    const [error, setError] = useState(null);
    const [loading, setLoading] = useState(false);
    const path = projectId ? `/api/factories/${encodeURIComponent(projectId)}/metrics` : '/api/metrics';
    const load = useCallback(() => {
        setLoading(true);
        getJson(`${path}?weeks=${weeks}`).then((value) => { setResult(value); setError(null); }, (failure) => setError(failure.message)).finally(() => setLoading(false));
    }, [path, weeks]);
    useEffect(() => { load(); }, [load]);

    const report = result?.report;
    const factory = projectId ? report?.factories?.[0] : null;
    return (
        <div className="space-y-4">
            <div className="flex flex-wrap items-center gap-2">
                {projectId && <SecondaryButton onClick={onBack}>All factories</SecondaryButton>}
                <h1 className="min-w-0 flex-1 text-lg font-semibold">Metrics</h1>
                <label className="flex items-center gap-2 text-sm text-muted-foreground">
                    Weeks
                    <select value={weeks} onChange={(event) => setWeeks(Number(event.target.value))} className="rounded-md border-input bg-background py-1 text-sm text-foreground">
                        {WEEK_CHOICES.map((choice) => <option key={choice} value={choice}>{choice}</option>)}
                    </select>
                </label>
                <SecondaryButton onClick={load} disabled={loading}>{loading ? 'Reading' : 'Refresh'}</SecondaryButton>
            </div>
            <p className="text-sm text-muted-foreground">Computed only from each factory&apos;s event log. Weeks are UTC, Monday to Sunday.{report ? ` Read at ${localDateTime(report.generatedAt)}.` : ''}</p>
            <StatusBanner status={result?.status ?? status} />
            {error && <GapBanner tone="danger" title="Metrics could not be read" testId="metrics-error">{error}</GapBanner>}
            {result?.error && <GapBanner tone="danger" title="Metrics could not be read" testId="metrics-error">{result.error.message}</GapBanner>}
            {!result && !error && <p className="text-sm text-muted-foreground">Reading the event logs...</p>}
            {report && (
                <>
                    <Baseline baseline={report.baseline} />
                    <p className="text-xs text-muted-foreground">{report.definitions.creationLabel}</p>
                    {factory ? <FactoryWeeks factory={factory} baseline={report.baseline} /> : <CurrentWeek report={report} onOpen={onOpen} />}
                    <Definitions definitions={report.definitions} />
                </>
            )}
        </div>
    );
}
