// One banner for everything the console could not read completely: an unknown status
// schema, a stale status, an incomplete event read, missing sequence numbers and
// session problems. Problems are listed, never collapsed into a count alone.

const TONES = {
    danger: { box: 'border-danger/30 bg-danger-surface text-danger', icon: 'M12 9v3.75m9-.75a9 9 0 11-18 0 9 9 0 0118 0zm-9 3.75h.008v.008H12v-.008z' },
    caution: { box: 'border-caution-icon/30 bg-caution-surface text-caution', icon: 'M12 9v3.75m-9.303 3.376c-.866 1.5.217 3.374 1.948 3.374h14.71c1.73 0 2.813-1.874 1.948-3.374L13.949 3.378c-.866-1.5-3.032-1.5-3.898 0L2.697 16.126zM12 15.75h.007v.008H12v-.008z' },
    info: { box: 'border-info-line bg-info-surface text-info', icon: 'M11.25 11.25l.041-.02a.75.75 0 011.063.852l-.708 2.836a.75.75 0 001.063.853l.041-.021M21 12a9 9 0 11-18 0 9 9 0 0118 0zm-9-3.75h.008v.008H12V8.25z' },
};

export default function GapBanner({ tone = 'caution', title, items = [], children, testId }) {
    const style = TONES[tone] ?? TONES.caution;
    return (
        <div role={tone === 'danger' ? 'alert' : 'status'} data-testid={testId} className={`flex gap-3 rounded-lg border px-4 py-3 text-sm ${style.box}`}>
            <svg className="mt-0.5 h-5 w-5 flex-shrink-0" fill="none" viewBox="0 0 24 24" strokeWidth={2} stroke="currentColor" aria-hidden="true">
                <path strokeLinecap="round" strokeLinejoin="round" d={style.icon} />
            </svg>
            <div className="min-w-0 space-y-1">
                <p className="font-semibold">{title}</p>
                {children && <div className="break-words">{children}</div>}
                {items.length > 0 && (
                    <ul className="list-disc space-y-0.5 ps-4">
                        {items.map((item, index) => <li key={index} className="break-words">{item}</li>)}
                    </ul>
                )}
            </div>
        </div>
    );
}

export function describeGap(gap) {
    if (gap.kind === 'out-of-order') return `seq ${gap.beforeSeq} arrived after seq ${gap.afterSeq}`;
    const range = gap.missing === 1 ? `seq ${gap.afterSeq + 1}` : `seq ${gap.afterSeq + 1}-${gap.beforeSeq - 1}`;
    return `${range} missing (${gap.missing} event${gap.missing === 1 ? '' : 's'} lost)`;
}

// The event log read state of one factory, as a banner, or nothing when it is whole.
export function EventReadBanner({ readState }) {
    if (!readState) return null;
    const items = (readState.gaps ?? []).map(describeGap);
    if (readState.error) {
        return <GapBanner tone="danger" title="The event log could not be read" testId="events-error">{readState.error.message}</GapBanner>;
    }
    if (readState.complete === false || items.length) {
        const title = readState.complete === false ? 'The event log read is incomplete' : 'The event log has gaps';
        return (
            <GapBanner tone="caution" title={title} items={items} testId="events-gaps">
                {readState.complete === false && 'A rotated segment is missing or rotations raced the read; events after the gap are still shown.'}
            </GapBanner>
        );
    }
    return null;
}
