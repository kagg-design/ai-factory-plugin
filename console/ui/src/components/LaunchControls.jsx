import { useCallback, useEffect, useRef, useState } from 'react';
import { factoryTitle, isLocalPage } from '../factories.js';
import { getJson, postJson, usePairing } from '../live.js';

const control = 'inline-flex min-h-9 items-center justify-center gap-1.5 rounded-lg border border-border px-2 py-1.5 text-xs font-medium transition hover:bg-muted disabled:opacity-50 focus-visible:ring-2 focus-visible:ring-primary sm:px-3 sm:text-sm';
const provider = { claude: 'Claude', codex: 'Codex', google: 'Gemini' };
const actionLabel = {
    start: 'Starting in the background...', stop: 'Stopping the factory...', terminal: 'Opening Windows Terminal...',
    'provider-start': 'Preparing the conversation...', 'provider-stop': 'Stopping the session...',
    'scheduler-restart': 'Restarting the scheduler...', 'scheduler-start': 'Starting the scheduler...',
    'scheduler-stop': 'Stopping the scheduler...', chat: 'Checking the saved conversation...',
};

function providerReady(row) {
    if (row.attached) return true;
    if (row.runtime === 'codex') return ['idle', 'working'].includes(row.process);
    if (row.runtime === 'google') return row.process === 'on demand';
    return row.process === 'running';
}

function needsStart(project, row) {
    return !providerReady(row) || (row.schedulerEnabled !== false && row.schedulerAuto !== false && !project.scheduler?.alive);
}

function confirmation(project, row, action) {
    if (action !== 'stop' && action !== 'provider-stop') return true;
    const name = provider[row.runtime];
    const whole = action === 'stop';
    const lines = [whole ? 'Stop factory ' + factoryTitle(project) + '?' : 'Stop ' + name + ' for ' + factoryTitle(project) + '?'];
    if (whole) lines.push('The scheduler will stop. If workers are still running, let them finish and try again.');
    if (row.runtime === 'claude') lines.push('Claude will disconnect. An active response may be interrupted.');
    if (row.runtime === 'codex') lines.push('Only this thread will be interrupted. The shared Codex server stays available.');
    lines.push('Conversation history and the queue will be kept.');
    return window.confirm(lines.join('\n\n'));
}

export function useLaunchers() {
    const pairing = usePairing();
    const paired = pairing === 'paired';
    const local = isLocalPage(window.location);
    const help = useRef(null);
    const explain = () => help.current?.showModal();
    const [rows, setRows] = useState(new Map());
    const [notice, setNotice] = useState({});
    const [error, setError] = useState('');
    const [batch, setBatch] = useState(false);
    const [loading, setLoading] = useState(true);
    // Session discovery can be slow. Preserve any settings saved after the
    // current snapshot was requested, even if its response arrives last.
    const reading = useRef(null);
    const refresh = useCallback(async () => {
        const changes = new Map();
        reading.current = changes;
        setLoading(true);
        try {
            const result = await getJson('/api/launchers');
            if (reading.current !== changes) return;
            const next = new Map(result.projects.map((row) => [row.projectId, row]));
            for (const [id, settings] of changes) next.set(id, { ...next.get(id), ...settings });
            setRows(next);
            setError('');
        } catch (failure) {
            if (reading.current === changes) setError(failure.message);
        } finally {
            if (reading.current === changes) {
                reading.current = null;
                setLoading(false);
            }
        }
    }, []);
    useEffect(() => {
        const update = () => { if (!document.hidden) refresh(); };
        update();
        const timer = setInterval(update, 30000);
        document.addEventListener('visibilitychange', update);
        return () => { reading.current = null; clearInterval(timer); document.removeEventListener('visibilitychange', update); };
    }, [refresh]);

    async function run(project, action, bulk = false) {
        if (!paired) return explain();
        const id = project.projectId;
        const row = rows.get(id);
        if (!confirmation(project, row, action)) return;
        const session = Object.hasOwn(actionLabel, action);
        const show = (message, extra) => setNotice((old) => ({ ...old, [id]: { message, ...extra } }));
        show(actionLabel[action] ?? 'Saving...', { busy: true });
        let message = '';
        try {
            const result = await postJson('/api/factories/' + encodeURIComponent(id) + '/launch', { action });
            if (!session) {
                const settings = { favorite: result.favorite, automatic: result.automatic, busy: false };
                reading.current?.set(id, settings);
                setRows((current) => new Map(current).set(id, { ...current.get(id), ...settings }));
                show('');
                return;
            }
            if (result.state === 'link') {
                const url = new URL(result.url);
                if (url.protocol !== 'https:' || url.host !== 'claude.ai' || !/^\/code\/session_[a-zA-Z0-9]+\/?$/.test(url.pathname)) throw new Error('Unrecognized Remote link.');
                show('Opening the saved chat...');
                window.location.assign(url.href);
                return;
            }
            const name = provider[row.runtime];
            const messages = {
                codex: result.remote === 'connected' ? 'Connected. Open the saved conversation in Codex.' : 'Codex Remote is ' + result.remote + '.',
                started: name + ' ready. Scheduler running.',
                stopped: 'Factory stopped. Conversation saved.',
                attached: 'A terminal is already attached.', starting: 'Terminal opened.',
                'provider-ready': name + ' ready. Scheduler unchanged.',
                'provider-stopped': name + ' stopped. Scheduler unchanged.',
                'scheduler-start': 'Scheduler started.', 'scheduler-stop': 'Scheduler stopped.', 'scheduler-restart': 'Scheduler restarted.',
            };
            message = messages[result.state] ?? 'Refresh sessions to check the result.';
            if (row.runtime === 'codex' && ['stopped', 'provider-stopped'].includes(result.state)) message += ' The shared Codex server stays available.';
            if (project.paused && ['start', 'scheduler-restart', 'scheduler-start'].includes(action)) message += ' Queue stays paused.';
        } catch (failure) {
            show(failure.message, { error: true });
            if (session && !bulk) await refresh();
            return;
        }
        if (!bulk) await refresh();
        show(message);
    }

    async function startFavorites(projects) {
        if (!paired) return explain();
        setBatch(true);
        try {
            for (const project of projects) await run(project, 'start', true);
        } finally { setBatch(false); refresh(); }
    }
    return { rows, notice, pairing, paired, local, batch, error, loading, refresh, run, startFavorites, help, explain };
}

function PairingHelp({ launch }) {
    const command = launch.local ? 'factory console pair' : 'factory console pair --phone';
    const [copy, setCopy] = useState('');
    async function copyCommand() {
        try {
            await navigator.clipboard.writeText(command);
            setCopy('Copied');
        } catch { setCopy('Select and copy the command above.'); }
    }
    return (
        <dialog ref={launch.help} aria-labelledby="pair-title" onClose={() => setCopy('')}
            className="!m-auto w-[calc(100%-2rem)] max-w-md space-y-4 rounded-xl border border-border bg-card p-5 text-sm text-foreground shadow-lg backdrop:bg-black/50">
            <h2 id="pair-title" className="text-lg font-semibold">Pair this browser</h2>
            {launch.local ? <>
                <p>Right-click the Factory icon in the Windows tray and choose <strong>Pair and open browser</strong>. Only the profile that opens the link gets access.</p>
                <p><strong>Did a different profile open?</strong> Run this command in your own PowerShell window. Paste the new link into this profile's address bar within 2 minutes.</p>
            </> : <p>Run the command in PowerShell on your computer. Open the new link on this phone within 10 minutes.</p>}
            <code className="block select-all rounded-lg bg-muted p-3">{command}</code>
            <p className="text-xs text-muted-foreground">Keep the link private. Pair again after a console restart.</p>
            <div className="flex flex-wrap items-center justify-between gap-2">
                <button type="button" className={control} onClick={() => launch.help.current.close()}>Close</button>
                <button type="button" className={control + ' bg-primary text-primary-foreground hover:bg-primary-strong'} onClick={copyCommand}>
                    {copy === 'Copied' ? copy : 'Copy command'}
                </button>
            </div>
            {copy && copy !== 'Copied' && <p role="status">{copy}</p>}
        </dialog>
    );
}

export function LaunchBar({ projects, launch }) {
    const favorites = projects.filter((p) => p.ok && launch.rows.get(p.projectId)?.favorite);
    const ready = favorites.filter((p) => {
        const row = launch.rows.get(p.projectId);
        return row.runtime && needsStart(p, row) && !row.pending && !row.busy && !launch.notice[p.projectId]?.busy;
    });
    return (
        <div className="space-y-2" data-testid="launch-bar">
            <div className="flex flex-wrap items-center justify-between gap-2">
                <div className="flex items-center gap-3">
                    <h2 className="text-base font-semibold">My factories</h2>
                    <span role="status" className={'text-xs ' + (launch.paired ? 'text-success' : 'text-muted-foreground')}>
                        {launch.paired ? 'Paired' : launch.pairing === 'unknown' ? 'Checking access...' : 'Read-only'}
                    </span>
                </div>
                <div className="flex flex-wrap items-center gap-2">
                    <button className={control} type="button" onClick={launch.refresh} disabled={launch.loading}>{launch.loading ? 'Checking sessions...' : 'Refresh sessions'}</button>
                    {launch.local && <button type="button" className="inline-flex min-h-9 items-center gap-2 rounded-lg bg-primary px-3 py-1.5 text-sm font-semibold text-primary-foreground hover:bg-primary-strong disabled:opacity-50"
                        onClick={() => launch.startFavorites(ready)} disabled={launch.paired && (!ready.length || launch.batch || !!launch.error)}>
                        <svg viewBox="0 0 16 16" className="h-3 w-3 fill-current" aria-hidden="true"><path d="M3 1L15 8L3 15Z" /></svg>
                        {launch.batch ? 'Starting...' : !launch.paired || (launch.loading && !launch.rows.size) ? 'Start favorites' : 'Start favorites (' + ready.length + ')'}
                    </button>}
                </div>
            </div>
            {!launch.paired && <PairingHelp launch={launch} />}
            {launch.pairing === 'unpaired' && (
                <div className="flex flex-wrap items-center justify-between gap-2 rounded-lg border border-info-line bg-info-surface px-3 py-2 text-sm text-info">
                    <span className="min-w-[12rem] flex-1">{launch.local
                        ? 'Pair this browser profile to save favorites, start factories and open chats.'
                        : 'Pair this phone to open chats.'}</span>
                    <button className="min-h-9 font-semibold underline underline-offset-4" type="button" aria-haspopup="dialog" onClick={launch.explain}>How to pair</button>
                </div>
            )}
            {launch.error && <p role="alert" className="text-sm text-danger">{launch.error}</p>}
        </div>
    );
}

export function LaunchControls({ project, launch, scheduler }) {
    const row = launch.rows.get(project.projectId) ?? {};
    const notice = launch.notice[project.projectId];
    const disabled = launch.paired && (row.busy || notice?.busy || launch.batch);
    const run = (action) => launch.run(project, action);
    const name = provider[row.runtime];
    const alive = project.scheduler?.alive;
    const available = !!name && !launch.error;
    const ready = providerReady(row);
    const active = row.runtime === 'codex' ? row.process === 'working' : row.process === 'running';
    const closeFirst = row.attached && row.runtime !== 'claude';
    const line = 'flex flex-wrap items-center justify-between gap-x-3 gap-y-1.5';
    const actions = 'flex flex-wrap items-center gap-1.5';
    function actionButton(action, label, blocked = false, style = '') {
        const pending = row.pending && !action.startsWith('scheduler-');
        return (
            <button type="button" className={control + ' ' + style} onClick={() => run(action)}
                disabled={disabled || (launch.paired && (!available || pending || blocked))}>
                {label}
            </button>
        );
    }
    return (
        <div className="mx-4 space-y-2 border-t border-border py-3" data-testid="launch-controls">
            {launch.local && <div className={line}>
                <div className={actions}>
                    <button type="button" disabled={disabled} aria-pressed={row.favorite} aria-label={'Favorite ' + factoryTitle(project)}
                        title={!launch.paired ? 'Pair this browser to manage favorites' : row.favorite ? 'Remove from favorites' : 'Add to favorites'}
                        className="inline-flex h-9 w-9 items-center justify-center rounded-lg text-muted-foreground hover:bg-muted aria-pressed:text-primary disabled:opacity-50"
                        onClick={() => run(row.favorite ? 'unfavorite' : 'favorite')}>
                        <svg viewBox="0 0 24 24" fill={row.favorite ? 'currentColor' : 'none'} stroke="currentColor" strokeWidth="1.7" className="h-5 w-5" aria-hidden="true"><path d="M12 2l3.1 6.5 7.1 1-5.2 5 1.3 7-6.3-3.3-6.3 3.3 1.3-7-5.2-5 7.1-1z" /></svg>
                    </button>
                    {row.favorite && <label className="inline-flex min-h-9 items-center gap-2 text-xs">
                        <input type="checkbox" className="rounded border-input text-primary" disabled={disabled} checked={row.automatic}
                            onChange={(e) => run(e.target.checked ? 'automatic' : 'manual')} /> Start at sign-in
                    </label>}
                </div>
                <div className={actions}>
                    {actionButton('start', 'Start', !needsStart(project, row), 'bg-primary text-primary-foreground hover:bg-primary-strong')}
                    {actionButton('stop', 'Stop factory', closeFirst || (!alive && !active && !row.attached && row.process !== 'unknown'), 'text-danger')}
                </div>
            </div>}
            {row.pending && <p className="text-xs text-warning">Pending launch or rotation. Check PowerShell.</p>}
            <div className={line}>
                {!name ? <span className="text-xs text-muted-foreground">{launch.loading ? 'Checking session...' : 'Session unavailable. Refresh sessions or check factory status.'}</span> :
                    <div className="flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-muted-foreground">
                        <span className="font-medium text-foreground">{name}</span>
                        <span className={ready ? 'text-success' : ''}>{row.process}</span>
                        {row.runtime !== 'google' && <span>{row.runtime === 'codex' ? 'Shared Remote' : 'Remote'} &middot; {row.remote}{row.remote === 'link available' && ' (unverified)'}</span>}
                    </div>}
                {name && <div className={actions}>
                    {launch.local && active && actionButton('provider-stop', 'Stop ' + name, closeFirst)}
                    {launch.local && !ready && actionButton('provider-start', (row.runtime === 'google' ? 'Prepare ' : 'Start ') + name)}
                    {row.runtime !== 'google' && actionButton('chat', row.runtime === 'codex' ? 'Connect Codex' :
                        row.process === 'stopped' ? 'Wake and open chat' : 'Open chat', !row.canChat, 'text-primary')}
                </div>}
            </div>
            {name && !row.pending && !row.canChat && row.runtime !== 'google' &&
                <p className="text-xs text-muted-foreground">Chat unavailable. Check <code>factory status</code> in this repository.</p>}
            {launch.local && <div className={line}>
                <p className="flex gap-3 text-xs"><span className="font-medium">Terminal</span>
                    <span className={row.attached ? 'text-success' : 'text-muted-foreground'}>{!name ? (launch.loading ? 'Checking...' : 'unknown') : row.attached ? 'attached' : 'closed'}</span>
                </p>
                {actionButton('terminal', 'Open terminal', row.attached)}
            </div>}
            <div className={line}>
                <div className="min-w-0 flex-1 basis-48">{scheduler}</div>
                {launch.local && <div className={actions}>
                    {alive ? actionButton('scheduler-stop', 'Stop scheduler') : actionButton('scheduler-start', 'Start scheduler', row.schedulerEnabled === false)}
                    {actionButton('scheduler-restart', 'Restart scheduler', row.schedulerEnabled === false)}
                </div>}
            </div>
            {row.schedulerEnabled === false && <p className="text-xs text-muted-foreground">Scheduler disabled in project settings.</p>}
            {launch.local && closeFirst && <p className="text-xs text-muted-foreground">Close the {name} terminal before stopping this factory.</p>}
            {notice?.message && <p role="status" className={'text-xs ' + (notice.error ? 'text-danger' : 'text-muted-foreground')}>{notice.message}</p>}
        </div>
    );
}
