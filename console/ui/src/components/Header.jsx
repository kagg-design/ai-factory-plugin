import { paths } from '../routes.js';
import { useTheme } from '../theme.js';
import { NavBadge } from './base.jsx';

const ICON = { viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor', strokeWidth: 2, strokeLinecap: 'round', strokeLinejoin: 'round', 'aria-hidden': true };
const THEMES = [
    { value: 'light', label: 'Light', path: 'M12 2v2M12 20v2m-7.07-14.07 1.41 1.41m11.32 11.32 1.41 1.41M2 12h2m16 0h2M6.34 17.66l-1.41 1.41M19.07 4.93l-1.41 1.41M16 12a4 4 0 1 1-8 0 4 4 0 0 1 8 0Z' },
    { value: 'dark', label: 'Dark', path: 'M12 3a6 6 0 0 0 9 9 9 9 0 1 1-9-9Z' },
    { value: 'system', label: 'System', path: 'M4 3h16a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2ZM8 21h8M12 17v4' },
];

// One icon button that steps Light, Dark, System, showing the choice in force.
export function ThemeToggle() {
    const { preference, setPreference } = useTheme();
    const index = Math.max(0, THEMES.findIndex((theme) => theme.value === preference));
    const current = THEMES[index];
    const next = THEMES[(index + 1) % THEMES.length];
    return (
        <button
            type="button"
            onClick={() => setPreference(next.value)}
            aria-label={`Theme: ${current.label}. Switch to ${next.label}.`}
            title="Theme"
            className="inline-flex h-9 w-9 flex-shrink-0 items-center justify-center rounded-lg text-muted-foreground transition-colors hover:bg-muted hover:text-foreground focus:outline-none focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary"
        >
            <svg className="h-[18px] w-[18px]" {...ICON}><path d={current.path} /></svg>
        </button>
    );
}

const CONNECTION = {
    live: { label: 'Live', dot: 'bg-success', text: 'text-success' },
    connecting: { label: 'Connecting', dot: 'bg-caution-icon', text: 'text-muted-foreground' },
    offline: { label: 'Reconnecting', dot: 'bg-danger', text: 'text-danger' },
};

export default function Header({ connection, onHome, onMetrics, metricsActive = false, waiting = 0, inbox = false }) {
    const state = CONNECTION[connection] ?? CONNECTION.connecting;
    return (
        <nav className="sticky top-0 z-30 border-b border-border bg-background pt-[env(safe-area-inset-top)]">
            <div className="mx-auto flex h-14 max-w-3xl items-center gap-3 px-4 sm:px-6">
                <button type="button" onClick={onHome} className="inline-flex min-w-0 items-center gap-2 text-[17px] font-bold tracking-tight text-foreground">
                    <span className="inline-flex h-7 w-7 flex-shrink-0 items-center justify-center rounded-md bg-primary text-xs font-bold text-primary-foreground">AF</span>
                    <span className="truncate">Factory console</span>
                </button>
                <span className="flex-1" />
                <button type="button" onClick={onMetrics} aria-current={metricsActive ? 'page' : undefined}
                    className={`rounded-lg px-2.5 py-1.5 text-sm font-medium transition-colors hover:bg-muted focus:outline-none focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary ${metricsActive ? 'text-primary' : 'text-muted-foreground hover:text-foreground'}`}>
                    Metrics
                </button>
                <a href={paths.inbox()} aria-current={inbox ? 'page' : undefined}
                    className={`inline-flex h-9 items-center rounded-lg px-2 text-sm font-semibold transition-colors hover:bg-muted focus:outline-none focus-visible:outline focus-visible:outline-2 focus-visible:outline-primary ${inbox ? 'text-primary' : 'text-foreground'}`}>
                    Inbox
                    <NavBadge count={waiting} label={`${waiting} waiting on you`} />
                </a>
                <span className={`inline-flex items-center gap-1.5 text-xs font-medium ${state.text}`} role="status" aria-live="polite">
                    <span className={`h-2 w-2 rounded-full ${state.dot}`} aria-hidden="true" />
                    {state.label}
                </span>
                <ThemeToggle />
            </div>
        </nav>
    );
}
