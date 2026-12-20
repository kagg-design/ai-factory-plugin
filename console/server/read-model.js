// The console's view of every factory on the machine. It reads only through
// `sources` (factory status --json, Read-FactoryEvents and the metrics computed
// from it, factory sessions) and keeps the results in memory; it writes nothing.

import { EventEmitter } from 'node:events';
import {
    checkStatusDocument, conversationProblems, findSequenceGaps, gapsWithin,
    isTaskId, lastSequence, projectDataPath, statusFingerprint, summarizeTasks,
} from './contracts.js';

const sourceError = (kind, error) => ({ kind, message: String(error?.message ?? error) });

// The most weeks a metrics request may ask for (?weeks=1-26).
export const METRICS_WEEKS = 26;

// The last `weeks` weeks of a report computed for METRICS_WEEKS. Gap lists
// are kept whole, as the bridge returns them for any number of weeks.
export function sliceMetrics(report, weeks) {
    if (!report || typeof report !== 'object') return report;
    const last = (list) => (Array.isArray(list) ? list.slice(-weeks) : list);
    return {
        ...report, weeks,
        factories: Array.isArray(report.factories) ? report.factories.map((factory) => ({ ...factory, weeks: last(factory?.weeks) })) : report.factories,
        total: report.total && { ...report.total, weeks: last(report.total.weeks) },
    };
}

export class ReadModel extends EventEmitter {
    // statusChangeMinMs: a changed state file triggers a status read no sooner
    // than this after the last one finished, because one read of every factory
    // can take seconds of pwsh time.
    constructor({ sources, statusFloorMs = 60_000, statusChangeMinMs = 20_000, probeIntervalMs = 2_000, reconcileThrottleMs = 15_000, metricsMaxAgeMs = 60_000, now = Date.now, log = () => {} }) {
        super();
        Object.assign(this, { sources, statusFloorMs, statusChangeMinMs, probeIntervalMs, reconcileThrottleMs, metricsMaxAgeMs, now, log });
        this.metrics = new Map();
        this.status = { fetchedAt: null, document: null, error: null };
        this.statusPrint = null;
        // Counts changes of the status document; cache keys use it, not the document.
        this.statusVersion = 0;
        this.statusPending = null;
        this.statusDirty = false;
        this.projects = new Map();
        this.reconciledAt = new Map();
        this.reconciling = new Map();
        this.fingerprints = null;
        this.timer = null;
        this.active = false;
        this.ticking = null;
    }

    statusSnapshot() {
        const { fetchedAt, document, error } = this.status;
        return { fetchedAt: fetchedAt && new Date(fetchedAt).toISOString(), stale: Boolean(error && document), error, document };
    }

    refreshStatus() {
        this.statusPending ??= (async () => {
            // A change seen while this read runs asks for the next one.
            this.statusDirty = false;
            const previous = { print: this.statusPrint, error: JSON.stringify(this.status.error) };
            // The ledger statuses in the document are no older than this.
            const startedAt = this.now();
            try {
                const document = await this.sources.readStatus();
                const problem = checkStatusDocument(document);
                // An unknown schema can change what a field means: show the error, not the data.
                this.status = problem
                    ? { fetchedAt: this.now(), startedAt, document: null, error: problem }
                    : { fetchedAt: this.now(), startedAt, document, error: null };
            } catch (error) {
                this.status = { ...this.status, fetchedAt: this.now(), error: sourceError('status-read', error) };
            }
            this.statusPrint = this.status.document ? statusFingerprint(this.status.document) : null;
            if (this.statusPrint !== previous.print) { this.statusVersion++; this.metrics.clear(); }
            if (this.statusPrint !== previous.print || JSON.stringify(this.status.error) !== previous.error) {
                this.emit('status', this.statusSnapshot());
            }
            return this.statusSnapshot();
        })().finally(() => { this.statusPending = null; });
        return this.statusPending;
    }

    async getStatus({ maxAgeMs = this.statusFloorMs } = {}) {
        const { fetchedAt } = this.status;
        if (fetchedAt !== null && this.now() - fetchedAt < maxAgeMs) return this.statusSnapshot();
        return this.refreshStatus();
    }

    // The status snapshot and the newest event of every factory whose log was read,
    // so the overview shows it without one factory read per card.
    async getOverview() {
        const snapshot = await this.getStatus();
        const lastEvents = {};
        for (const project of snapshot.document?.projects ?? []) {
            const entry = this.projects.get(project?.projectId);
            if (entry) lastEvents[project.projectId] = entry.events.at(-1) ?? null;
        }
        return { ...snapshot, lastEvents };
    }

    async findProject(projectId) {
        const snapshot = await this.getStatus();
        const project = (snapshot.document?.projects ?? []).find((entry) => entry?.projectId === projectId) ?? null;
        return { snapshot, project };
    }

    // One whole-project read; gaps are only meaningful across the whole log.
    async readProjectEvents(project) {
        const projectData = projectDataPath(project);
        const previous = this.projects.get(project.projectId) ?? null;
        let entry;
        if (!projectData) {
            entry = { readAt: this.now(), events: [], complete: false, passes: 0, replayedStatuses: {}, gaps: [], error: { kind: 'project-path', message: 'The status entry names no usable runtime home.' } };
        } else {
            try {
                const result = await this.sources.readEvents({ projectData });
                const events = Array.isArray(result?.events) ? result.events : [];
                entry = {
                    readAt: this.now(), events, complete: result?.complete === true, passes: result?.passes ?? null,
                    replayedStatuses: result?.replayedStatuses ?? {}, gaps: findSequenceGaps(events), error: null,
                };
            } catch (error) {
                entry = { ...(previous ?? { events: [], complete: false, passes: 0, replayedStatuses: {}, gaps: [] }), readAt: this.now(), error: sourceError('events-read', error) };
            }
        }
        this.projects.set(project.projectId, entry);
        const known = new Set((previous?.events ?? []).map((event) => event?.eventId));
        const added = previous ? entry.events.filter((event) => !known.has(event?.eventId)) : [];
        const state = readState(entry);
        const stable = (value) => JSON.stringify({ ...value, readAt: null });
        if (added.length || !previous || stable(readState(previous)) !== stable(state)) {
            // Metrics come from the same log; a change makes the next request read them again.
            this.metrics.clear();
            this.emit('events', { projectId: project.projectId, events: added, readState: state, baseline: !previous, lastEvent: entry.events.at(-1) ?? null });
        }
        return entry;
    }

    async projectEvents(project) {
        return this.projects.get(project.projectId) ?? this.readProjectEvents(project);
    }

    async getFactory(projectId) {
        const { snapshot, project } = await this.findProject(projectId);
        if (!project) return null;
        const entry = await this.projectEvents(project);
        return {
            status: { fetchedAt: snapshot.fetchedAt, stale: snapshot.stale, error: snapshot.error },
            project,
            events: { ...readState(entry), replayedStatuses: entry.replayedStatuses, recent: entry.events.slice(-50) },
            history: summarizeTasks(entry.events),
        };
    }

    async getTaskEvents(projectId, taskId) {
        const { project } = await this.findProject(projectId);
        if (!project) return null;
        const whole = await this.projectEvents(project);
        let read;
        try {
            read = await this.sources.readEvents({ projectData: projectDataPath(project), taskId });
        } catch (error) {
            read = { events: [], complete: false, passes: null, error: sourceError('events-read', error) };
        }
        const events = Array.isArray(read?.events) ? read.events : [];
        const replayed = read?.replayedStatuses ?? {};
        return {
            projectId, taskId, events, complete: read?.complete === true, passes: read?.passes ?? null,
            error: read?.error ?? whole.error ?? null,
            replayedStatus: Object.hasOwn(replayed, taskId) ? replayed[taskId] : null,
            projectComplete: whole.complete, projectGaps: whole.gaps, gapsInTaskRange: gapsWithin(whole.gaps, events),
        };
    }

    // Weekly metrics of every factory, or of one (null when it is not in the
    // status document). Computed by the bridge from Read-FactoryEvents; the
    // status document only names the factories and the ledger statuses that
    // the replay is checked against. The bridge always computes the most weeks
    // and a request gets its last `weeks` of them. Concurrent requests share
    // one read, and a result is reused until the log or the status document
    // changes or metricsMaxAgeMs passes.
    async getMetrics({ weeks = 8, projectId = null } = {}) {
        const snapshot = await this.getStatus();
        const listed = snapshot.document?.projects ?? [];
        const projects = projectId === null ? listed : listed.filter((entry) => entry?.projectId === projectId);
        if (projectId !== null && projects.length === 0) return null;
        const status = { fetchedAt: snapshot.fetchedAt, stale: snapshot.stale, error: snapshot.error };
        if (!snapshot.document) return { status, scope: projectId === null ? 'all' : 'factory', projectId, report: null, error: null };
        const key = JSON.stringify([projectId, this.statusVersion]);
        let cached = this.metrics.get(key);
        if (!cached || this.now() - cached.at >= this.metricsMaxAgeMs) {
            cached = { at: this.now(), result: this.readMetrics(key, projects, projectId) };
            this.metrics.set(key, cached);
        }
        const result = await cached.result;
        return { status, ...result, report: sliceMetrics(result.report, weeks) };
    }

    readMetrics(key, projects, projectId) {
        const ledgerAt = new Date(this.status.startedAt ?? this.status.fetchedAt).toISOString();
        const scope = projectId === null ? 'all' : 'factory';
        return this.sources.readMetrics({ projects: projects.map((project) => metricsRequest(project, ledgerAt)), weeks: METRICS_WEEKS, now: new Date(this.now()).toISOString() })
            .then((report) => ({ scope, projectId, report, error: null }),
                (error) => {
                    this.metrics.delete(key);
                    return { scope, projectId, report: null, error: sourceError('metrics-read', error) };
                });
    }

    // One reconciliation per project at a time: concurrent readers share it.
    // Resolves to null when the last one is younger than the throttle window.
    reconcileProject(projectId, repositoryPath) {
        if (this.reconciling.has(projectId)) return this.reconciling.get(projectId);
        const last = this.reconciledAt.get(projectId) ?? null;
        if (last !== null && this.now() - last < this.reconcileThrottleMs) return Promise.resolve(null);
        const pending = (async () => {
            const result = { ran: false, error: null };
            try {
                await this.sources.reconcile({ repositoryPath });
                result.ran = true;
            } catch (error) {
                result.error = sourceError('reconcile', error);
            }
            this.reconciledAt.set(projectId, this.now());
            return result;
        })().finally(() => this.reconciling.delete(projectId));
        this.reconciling.set(projectId, pending);
        return pending;
    }

    // `factory sessions` does not reconcile, so `factory status` runs first, at most once per throttle window.
    async getConversation(projectId, taskId, { offset = 0, limit = 100 } = {}) {
        const { project } = await this.findProject(projectId);
        if (!project) return null;
        const repositoryPath = project.repositoryPath;
        if (!repositoryPath) {
            return { projectId, taskId, conversation: null, problems: [], reconcile: null, error: { kind: 'repository-unresolved', message: 'The factory has no known repository path; its sessions cannot be read.' } };
        }
        // Nothing is started for a task the status document does not list.
        if (!isTaskId(taskId) || !(project.tasks ?? []).some((task) => task?.taskId === taskId)) return { unknownTask: true };
        const shared = await this.reconcileProject(projectId, repositoryPath);
        const reconcile = { ran: shared?.ran ?? false, at: new Date(this.reconciledAt.get(projectId)).toISOString(), error: shared?.error ?? null };
        try {
            const conversation = await this.sources.readConversation({ repositoryPath, taskId, offset, limit });
            return { projectId, taskId, conversation, problems: conversationProblems(conversation), reconcile, error: null };
        } catch (error) {
            return { projectId, taskId, conversation: null, problems: [], reconcile, error: sourceError('sessions-read', error) };
        }
    }

    // Polling runs only while someone watches the stream.
    setActive(active) {
        if (active === this.active) return;
        this.active = active;
        if (active) this.schedule(0);
        else clearTimeout(this.timer);
    }

    schedule(delay) {
        clearTimeout(this.timer);
        this.timer = setTimeout(() => {
            this.ticking = this.tick().catch((error) => this.log(`console poll failed: ${error.message}`))
                .finally(() => { this.ticking = null; if (this.active) this.schedule(this.probeIntervalMs); });
        }, delay);
        this.timer.unref?.();
    }

    // State and log files are only stat-ed by the bridge, as change triggers.
    async tick() {
        const projects = this.status.document?.projects ?? [];
        const targets = projects.map((project) => ({ projectId: project.projectId, projectData: projectDataPath(project) }))
            .filter((target) => target.projectData);
        const homes = this.status.document?.machine?.runtimeHomes ?? [];
        let probe = null;
        try {
            probe = await this.sources.probe({ projects: targets, homes });
        } catch (error) {
            this.log(`console probe failed: ${error.message}`);
        }
        const before = this.fingerprints;
        this.fingerprints = probe;
        const stateChanged = (id) => before?.projects?.[id]?.state !== probe?.projects?.[id]?.state;
        if (!before || !probe || JSON.stringify(before.homes) !== JSON.stringify(probe.homes) ||
            targets.some((target) => stateChanged(target.projectId))) this.statusDirty = true;
        const sinceRead = this.status.fetchedAt === null ? Infinity : this.now() - this.status.fetchedAt;
        const statusDue = sinceRead >= this.statusFloorMs || (this.statusDirty && sinceRead >= this.statusChangeMinMs);
        // A status read can take seconds of pwsh time; new events do not wait behind it.
        const statusRead = statusDue ? this.refreshStatus() : null;
        // Awaited only after the event reads; a rejection before then is not unhandled,
        // and still reaches the tick's own catch through the await below.
        statusRead?.catch(() => {});
        const eventsChanged = (project) => !this.projects.has(project.projectId) || !before || !probe ||
            before.projects?.[project.projectId]?.events !== probe.projects?.[project.projectId]?.events;
        for (const project of this.status.document?.projects ?? []) {
            if (eventsChanged(project)) await this.readProjectEvents(project);
        }
        if (!statusRead) return;
        await statusRead;
        // A factory the status read just found gets its first event read now.
        for (const project of this.status.document?.projects ?? []) {
            if (!this.projects.has(project.projectId)) await this.readProjectEvents(project);
        }
    }

    async close() {
        this.setActive(false);
        await this.ticking;
    }
}

// What the bridge needs to read one factory's metrics. A factory the status
// document could not read, or one without a usable runtime home, is passed on
// as an error, so the report shows it as a gap instead of zeros. ledgerAt is
// when the status read began: the replay is not checked for a task with a
// newer event, because it may have moved after its ledger status was read.
function metricsRequest(project, ledgerAt) {
    const identity = { projectId: String(project?.projectId ?? ''), name: String(project?.name ?? project?.projectId ?? '') };
    if (!project?.ok) return { ...identity, error: { kind: 'factory-unreadable', message: project?.error?.message ?? 'The factory state could not be read.' } };
    const projectData = projectDataPath(project);
    if (!projectData) return { ...identity, error: { kind: 'project-path', message: 'The status entry names no usable runtime home.' } };
    const ledgerStatuses = {};
    for (const task of project.tasks ?? []) {
        if (typeof task?.taskId === 'string' && task.taskId) ledgerStatuses[task.taskId] = String(task.status ?? '');
    }
    return { ...identity, projectData, ledgerStatuses, ledgerAt };
}

export function readState(entry) {
    return {
        complete: entry.complete, passes: entry.passes, gaps: entry.gaps, error: entry.error,
        count: entry.events.length, lastSeq: lastSequence(entry.events),
        readAt: entry.readAt && new Date(entry.readAt).toISOString(),
    };
}
