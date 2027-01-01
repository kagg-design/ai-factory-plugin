// Base components adapted from the design system's own: the same classes and tokens,
// trimmed to what the console uses.

export function PrimaryButton({ className = '', disabled, children, type = 'button', ...props }) {
    return (
        <button
            {...props}
            type={type}
            disabled={disabled}
            className={`inline-flex items-center rounded-md border border-transparent bg-primary px-4 py-2 text-xs font-semibold uppercase tracking-widest text-primary-foreground transition duration-150 ease-in-out hover:bg-primary/90 focus:bg-primary/90 focus:outline-none focus:ring-2 focus:ring-primary focus:ring-offset-2 active:bg-primary/80 ${disabled ? 'opacity-25' : ''} ${className}`}
        >
            {children}
        </button>
    );
}

export function SecondaryButton({ className = '', disabled, children, type = 'button', ...props }) {
    return (
        <button
            {...props}
            type={type}
            disabled={disabled}
            className={`inline-flex items-center rounded-md border border-input bg-background px-4 py-2 text-xs font-semibold uppercase tracking-widest text-foreground shadow-sm transition duration-150 ease-in-out hover:bg-muted focus:outline-none focus:ring-2 focus:ring-primary focus:ring-offset-2 disabled:opacity-25 ${className}`}
        >
            {children}
        </button>
    );
}

// Four colour pairs and no fifth: a status the map does not know is grey.
const STATUS_STYLES = {
    running: 'bg-success-surface text-success',
    working: 'bg-success-surface text-success',
    healthy: 'bg-success-surface text-success',
    ok: 'bg-success-surface text-success',
    idle: 'bg-muted text-foreground',
    stopped: 'bg-muted text-foreground',
    paused: 'bg-caution-surface text-caution',
    stale: 'bg-caution-surface text-caution',
    superseded: 'bg-muted text-foreground',
    failing: 'bg-danger-surface text-danger',
    dead: 'bg-danger-surface text-danger',
    error: 'bg-danger-surface text-danger',
    missing: 'bg-danger-surface text-danger',
    rejected: 'bg-danger-surface text-danger',
    unreadable: 'bg-danger-surface text-danger',
    unscoped: 'bg-caution-surface text-caution',
};

export function StatusBadge({ status, label, className = '' }) {
    const style = STATUS_STYLES[status] ?? 'bg-muted text-foreground';
    return (
        <span className={`inline-flex items-center rounded-full px-2.5 py-0.5 text-xs font-medium ${style} ${className}`}>
            {label ?? status}
        </span>
    );
}

// Whether a factory runs (runState in ../factories.js): a dot and always a word.
const RUN_STATES = {
    running: { label: 'Running', dot: 'bg-success', text: 'text-success' },
    paused: { label: 'Paused', dot: 'bg-caution-icon', text: 'text-caution' },
    stopped: { label: 'Stopped', dot: 'bg-muted-foreground', text: 'text-muted-foreground' },
    checking: { label: 'Checking...', dot: 'bg-muted-foreground', text: 'text-muted-foreground' },
};

export function RunIndicator({ state }) {
    const { label, dot, text } = RUN_STATES[state];
    return (
        <span className={`inline-flex flex-shrink-0 items-center gap-1.5 text-xs font-medium ${text}`} data-testid="run-indicator">
            <span className={`h-2.5 w-2.5 rounded-full ${dot}`} aria-hidden="true" />
            {label}
        </span>
    );
}

// The count bubble: nothing at zero, "9+" above nine, the exact number for screen readers.
export function NavBadge({ count, label }) {
    if (!count || count < 1) return null;
    return (
        <span className="ms-1.5 inline-flex h-5 min-w-[1.25rem] items-center justify-center rounded-full bg-count px-1 text-xs font-semibold leading-none text-on-count">
            <span aria-hidden="true">{count > 9 ? '9+' : count}</span>
            <span className="sr-only">{label ?? `${count} pending`}</span>
        </span>
    );
}

export function Card({ as: Element = 'section', className = '', children, ...props }) {
    return (
        <Element {...props} className={`rounded-lg bg-card shadow-card ${className}`}>
            {children}
        </Element>
    );
}

export function Stat({ label, value, tone = 'text-foreground' }) {
    return (
        <div className="min-w-0">
            <div className={`text-lg font-semibold leading-tight ${tone}`}>{value}</div>
            <div className="break-words text-xs text-muted-foreground">{label}</div>
        </div>
    );
}
