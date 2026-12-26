// Per-console preferences, shared across paired browsers. No remote links or
// commands are persisted. Only the installed logon launcher requests auto-start.
import fs from 'node:fs';
import path from 'node:path';
import { isProjectId } from './contracts.js';

const failure = (status, message) => ({ status, body: { error: { kind: 'launcher', message } } });
const ok = (body) => ({ status: 200, body });
const settings = ['favorite', 'unfavorite', 'automatic', 'manual'];
const outcomes = new Map([
    ['start', ['started', 'provider-ready']], ['stop', ['stopped']],
    ['terminal', ['attached', 'starting']], ['chat', ['codex', 'link']],
    ['provider-start', ['provider-ready']], ['provider-stop', ['provider-stopped']],
    ['scheduler-start', ['scheduler-start']], ['scheduler-stop', ['scheduler-stop']], ['scheduler-restart', ['scheduler-restart']],
]);
export const isLaunchAction = (action) => outcomes.has(action);

function readFavorites(file) {
    try {
        const saved = JSON.parse(fs.readFileSync(file, 'utf8'));
        if (saved?.version !== 1 || !Array.isArray(saved.favorites) ||
            !saved.favorites.every((item) => isProjectId(item?.projectId) && typeof item.automatic === 'boolean')) throw new Error();
        return new Map(saved.favorites.map(({ projectId, automatic }) => [projectId, automatic]));
    } catch (error) {
        if (error.code === 'ENOENT') return new Map();
        throw new Error('Cannot read console favorites. Check launchers.json.');
    }
}

export function createLaunchers({ directory, sources, readModel, log = () => {} }) {
    const file = path.join(directory, 'launchers.json');
    const pending = new Set();
    let latest = null;
    let reading = null;
    let generation = 0;
    function invalidate() { generation++; latest = null; }
    async function list() {
        if (latest && Date.now() - latest.at < 5000) return latest.projects;
        const revision = generation;
        if (reading?.revision !== revision) {
            const promise = sources.launch('list').then(({ projects }) => {
                if (!Array.isArray(projects)) throw new Error('Cannot read launcher status.');
                if (revision === generation) latest = { at: Date.now(), projects };
                return projects;
            }).finally(() => { if (reading?.revision === revision) reading = null; });
            reading = { revision, promise };
        }
        return reading.promise;
    }
    function save(id, action) {
        // Synchronous read/replace keeps simultaneous changes to different stars.
        const favorites = readFavorites(file);
        if (action === 'unfavorite') favorites.delete(id);
        else if (action === 'favorite') { if (!favorites.has(id)) favorites.set(id, false); }
        else if (favorites.has(id)) favorites.set(id, action === 'automatic');
        else return failure(409, 'Favorite this factory before changing its sign-in setting.');
        const rows = Array.from(favorites, ([projectId, automatic]) => ({ projectId, automatic }));
        const temp = file + '.' + process.pid + '.tmp';
        fs.writeFileSync(temp, JSON.stringify({ version: 1, favorites: rows }), { mode: 0o600 });
        fs.renameSync(temp, file);
        return ok({ favorite: favorites.has(id), automatic: favorites.get(id) === true });
    }
    async function overview() {
        const projects = await list();
        const favorites = readFavorites(file);
        return { projects: projects.map(({ projectId, runtime, process, remote, attached, pending: blocked, canChat, schedulerEnabled, schedulerAuto }) => ({
            projectId, runtime, process, remote, attached, pending: blocked, canChat,
            schedulerEnabled, schedulerAuto,
            busy: pending.has(projectId), favorite: favorites.has(projectId), automatic: favorites.get(projectId) === true,
        })) };
    }
    async function perform(id, body, local) {
        const action = body?.action;
        if (!isProjectId(id) || (!settings.includes(action) && !isLaunchAction(action)) || Object.keys(body).length !== 1) {
            return failure(400, 'Give a factory ID and one supported action.');
        }
        if (!local && action !== 'chat') return failure(403, 'Only the paired computer can control factories.');
        if (pending.has(id)) return failure(409, 'Another action is in progress for this factory.');
        pending.add(id);
        let release = true;
        try {
            const { document, error } = await readModel.getStatus();
            const project = document?.projects?.find((p) => p?.projectId === id);
            if (error || !project?.ok || project.orphaned || !project.repositoryPath) return failure(409, 'Refresh the factory list and check the repository.');
            if (settings.includes(action)) return save(id, action);
            // The native side rechecks the canonical Git root, active home and
            // saved identity even if the last overview is stale.
            const result = await sources.launch(action, id);
            if (result.error) return failure(409, result.error);
            if (action !== 'chat' && outcomes.get(action).includes(result.state)) {
                return ok({ state: result.state });
            }
            if (action === 'chat' && result.state === 'link' && /^https:\/\/claude\.ai\/code\/session_[a-zA-Z0-9]+\/?$/.test(result.url)) {
                return ok({ state: 'link', url: result.url });
            }
            if (action === 'chat' && result.state === 'codex') return ok({ state: 'codex', remote: result.remote });
            return failure(409, 'No verified session was returned.');
        } catch (error) {
            if (error.exited) {
                release = false;
                error.exited.finally(() => { pending.delete(id); invalidate(); });
            }
            log('launcher ' + action + ' failed for ' + id);
            return failure(503, error.exited ? 'Still running. Refresh before retrying.' : 'Check factory status and the console log.');
        } finally {
            if (release) pending.delete(id);
            if (!settings.includes(action)) {
                invalidate();
                // A failed full stop can still have stopped the scheduler.
                if (action === 'start' || action === 'stop' || action.startsWith('scheduler-')) readModel.refreshStatus().catch(() => {});
            }
        }
    }
    async function startFavorites(automaticOnly) {
        for (const [id, automatic] of readFavorites(file)) {
            if (automaticOnly && !automatic) continue;
            const result = await perform(id, { action: 'start' }, true);
            log('background start ' + id + ': ' + (result.body.state ?? result.body.error.message));
        }
    }
    return { overview, perform, startFavorites };
}
