// The console's view of every factory on the machine. It reads only through
// `sources` (factory status --json, Read-FactoryEvents and the metrics computed
// from it, factory sessions, factory question list --json, factory inspect)
// and keeps the results in memory; it writes nothing.

import { EventEmitter } from 'node:events';
import { decisionVersion, isDecisionTask } from './answers.js';
import {
    checkQuestionList, checkStatusDocument, conversationNotices, conversationProblems, factoryTitle, findSequenceGaps, gapsWithin,
    isOrphaned, isTaskId, lastSequence, projectDataPath, statusFingerprint, summarizeTasks,
} from './contracts.js';
import {
    ConversationStore, describeMatch, findMatches, FULL_PAGE, locateMessage, pageFits, pageOf, readWholeConversation,
} from './conversation-store.js';
import { buildInbox, parseInspectDetails, parseTaskDetails, questionAnchor } from './inbox.js';

const sourceError = (kind, error) => ({ kind, message: String(error?.message ?? error) });
// Events after which a factory's open records or their answerable flag can differ.
const INBOX_EVENT = /^(question-record\.|question\.|task\.|go$)/;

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

// Runs at most `limit` of the given jobs at a time, in the order they came.
export function createLimiter(limit) {
    let running = 0;
    const waiting = [];
    const next = () => {
        if (running >= limit || !waiting.length) return;
        running++;
        const { job, resolve, reject } = waiting.shift();
        Promise.resolve().then(job).then(resolve, reject).finally(() => { running--; next(); });
    };
    return (job) => new Promise((resolve, reject) => { waiting.push({ job, resolve, reject }); next(); });
}

// The most recently finished tasks a factory search reads besides the unfinished ones.
export const SEARCH_FINISHED = 10;

// The finished tasks the status document names (docs/status-json.md), newest first.
const finishedTasks = (project) => (Array.isArray(project?.finishedTasks) ? project.finishedTasks : []).filter((task) => isTaskId(task?.taskId));

// The factories the console shows and watches: every one but old records without a repository.
const liveProjects = (document) => (document?.projects ?? []).filter((project) => !isOrphaned(project));

const projectPrints = (document) => new Map((document?.projects ?? []).map((project) => [project?.projectId, statusFingerprint(project)]));

export class ReadModel extends EventEmitter {
    // statusChangeMinMs: a changed state file triggers a status read no sooner
    // than this after the last one finished, because one read of every factory
    // can take seconds of pwsh time.
    // searchBudgetMs: how long a search waits for whole-conversation reads; the
    // reads go on in the background and the answer lists the pending tasks.
    // searchFreshMs: how long a finished search job answers new queries.
    // readConcurrency: question lists and inspect reads run at most this many at a time.
    // questionMinIntervalMs: a factory's question list is read again no sooner
    // than this after its last read; a change inside the interval is read at its end.
    constructor({ sources, statusFloorMs = 60_000, statusChangeMinMs = 20_000, probeIntervalMs = 2_000, reconcileThrottleMs = 15_000, metricsMaxAgeMs = 60_000, searchBudgetMs = 4_000, searchFreshMs = 30_000, searchJobsMax = 8, conversationStore = null,
        readConcurrency = 2, questionMinIntervalMs = 10_000, now = Date.now, log = () => {} }) {
        super();
        Object.assign(this, { sources, statusFloorMs, statusChangeMinMs, probeIntervalMs, reconcileThrottleMs, metricsMaxAgeMs, searchBudgetMs, searchFreshMs, searchJobsMax, questionMinIntervalMs, now, log });
        this.metrics = new Map();
        this.conversations = conversationStore ?? new ConversationStore({ now });
        this.searchJobs = new Map();
        this.limit = createLimiter(readConcurrency);
        this.questionTimers = new Map();
        this.projectPrints = new Map();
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
        this.questions = new Map();
        this.questionReads = new Map();
        this.questionGeneration = 0;
        this.details = new Map();
        this.detailReads = new Map();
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
            // Only the factories whose entry changed read their questions again.
            if (this.status.document) {
                const prints = projectPrints(this.status.document);
                for (const id of new Set([...prints.keys(), ...this.projectPrints.keys()])) {
                    if (prints.get(id) !== this.projectPrints.get(id)) this.invalidateQuestions(id);
                }
                this.projectPrints = prints;
            }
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
        for (const project of liveProjects(snapshot.document)) {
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

    // A task route of an old record answers { orphaned: true }: nothing of it
    // is read, reconciled or inspected.
    async findLiveProject(projectId) {
        const found = await this.findProject(projectId);
        return { ...found, orphaned: isOrphaned(found.project) };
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
        if (previous && added.some((event) => INBOX_EVENT.test(String(event?.type ?? '')))) this.questionsChanged(project.projectId);
        return entry;
    }

    // The factory's records may have changed: read them again and tell the stream.
    // list: a `question list --json --all` the caller just read (after an answer),
    // kept as the current read instead.
    questionsChanged(projectId, list = null) {
        if (list && !checkQuestionList(list, projectId)) {
            this.questionGeneration++;
            this.questions.set(projectId, { readAt: this.now(), records: list.records.filter((record) => record?.status === 'open'), error: null, stale: false });
        } else {
            this.invalidateQuestions(projectId);
        }
        this.emit('questions', { projectId });
    }

    // Marks one factory's question read, or every one, as stale; a read already
    // running when this happens is not kept as current.
    invalidateQuestions(projectId = null) {
        this.questionGeneration++;
        for (const [id, entry] of this.questions) if (projectId === null || id === projectId) entry.stale = true;
    }

    // Open question records of one factory from `factory question list --json`.
    // A stale read younger than questionMinIntervalMs is served as it is, and
    // one read runs when the interval ends; the stream hears of any change.
    projectQuestions(project) {
        const id = project.projectId;
        const entry = this.questions.get(id);
        const age = entry ? this.now() - entry.readAt : Infinity;
        if (entry && !entry.stale && age < this.statusFloorMs) return Promise.resolve(entry);
        if (this.questionReads.has(id)) return this.questionReads.get(id);
        if (entry && age < this.questionMinIntervalMs) {
            this.readQuestionsLater(project, this.questionMinIntervalMs - age);
            return Promise.resolve(entry);
        }
        const generation = this.questionGeneration;
        const startedAt = this.now();
        const pending = this.limit(async () => {
            let next;
            try {
                const list = await this.sources.readQuestions({ repositoryPath: project.repositoryPath });
                const problem = checkQuestionList(list, id);
                next = { readAt: this.now(), records: problem ? [] : list.records, error: problem };
            } catch (error) {
                next = { readAt: this.now(), records: entry?.records ?? [], error: sourceError('questions-read', error) };
            }
            next.stale = generation !== this.questionGeneration;
            // A list stored after this read started (an answer's) is newer.
            const current = this.questions.get(id);
            if (next.stale && current && current !== entry && current.readAt >= startedAt) return current;
            this.questions.set(id, next);
            return next;
        }).finally(() => this.questionReads.delete(id));
        this.questionReads.set(id, pending);
        return pending;
    }

    readQuestionsLater(project, delay) {
        const id = project.projectId;
        if (this.questionTimers.has(id)) return;
        const timer = setTimeout(async () => {
            this.questionTimers.delete(id);
            const before = JSON.stringify(this.questions.get(id)?.records ?? null);
            const after = await this.projectQuestions(project).catch(() => null);
            if (after && JSON.stringify(after.records) !== before) this.emit('questions', { projectId: id });
        }, Math.max(0, delay));
        timer.unref?.();
        this.questionTimers.set(id, timer);
    }

    async getInbox() {
        const snapshot = await this.getStatus();
        const projects = liveProjects(snapshot.document).filter((project) => project?.ok && project.repositoryPath);
        // The limiter runs these one or two at a time.
        await Promise.all(projects.map((project) => this.projectQuestions(project)));
        return {
            generatedAt: new Date(this.now()).toISOString(),
            status: { fetchedAt: snapshot.fetchedAt, stale: snapshot.stale, error: snapshot.error },
            ...buildInbox(snapshot.document, this.questions),
        };
    }

    // The conversation anchor where an open record's question arose, or null.
    async getQuestionAnchor(projectId, recordId) {
        const { project, orphaned } = await this.findLiveProject(projectId);
        if (!project) return null;
        if (orphaned) return { orphaned: true };
        const entry = project.ok && project.repositoryPath ? await this.projectQuestions(project) : null;
        const record = entry?.records.find((item) => item?.id === recordId && item.projectId === projectId);
        if (!record) return { unknownRecord: true };
        const page = 1000;
        let read = await this.getConversation(projectId, record.taskId, { offset: 0, limit: page });
        const total = read?.conversation?.paging?.total ?? 0;
        if (total > page) read = await this.getConversation(projectId, record.taskId, { offset: total - page, limit: page });
        const error = read?.unknownTask ? { kind: 'unknown-task', message: `Task '${record.taskId}' is not in the status document.` } : read?.error ?? null;
        return { projectId, recordId, taskId: record.taskId, anchor: questionAnchor(read?.conversation?.messages, record), error };
    }

    // Plan, review risks and My Call of a GO or MY CALL task, per shown version.
    async getDecisionDetails(projectId, taskId) {
        const { project, orphaned } = await this.findLiveProject(projectId);
        if (!project) return null;
        if (orphaned) return { orphaned: true };
        const task = (project.tasks ?? []).find((item) => item?.taskId === taskId);
        if (!task || !isDecisionTask(task)) return { notWaiting: true };
        const version = decisionVersion(task);
        const key = `${projectId}/${taskId}`;
        if (this.details.get(key)?.version === version) return this.details.get(key).value;
        if (!project.repositoryPath) return { projectId, taskId, version, details: null, error: { kind: 'repository-unresolved', message: 'The factory has no known repository path.' } };
        // One inspect per task version at a time, through the shared limiter.
        const reading = `${key}@${version}`;
        if (this.detailReads.has(reading)) return this.detailReads.get(reading);
        const pending = this.limit(async () => {
            try {
                const value = { projectId, taskId, version, details: parseInspectDetails(await this.sources.readTaskDetails({ repositoryPath: project.repositoryPath, taskId })), error: null };
                this.details.set(key, { version, value });
                return value;
            } catch (error) {
                return { projectId, taskId, version, details: null, error: sourceError('inspect-read', error) };
            }
        }).finally(() => this.detailReads.delete(reading));
        this.detailReads.set(reading, pending);
        return pending;
    }

    // State, reason, branch, commit, worktree and review verdict of a task the
    // factory knows, from `factory inspect -NoReconcile`, once per status read
    // of the task: { unknownTask: true } for any other ID, nothing is read then.
    async getTaskDetails(projectId, taskId) {
        const { project, orphaned } = await this.findLiveProject(projectId);
        if (!project) return null;
        if (orphaned) return { orphaned: true };
        if (!(await this.knowsTask(project, taskId))) return { unknownTask: true };
        const task = (project.tasks ?? []).find((item) => item?.taskId === taskId) ?? null;
        // A finished task no longer changes: its version is its finished entry,
        // so a status read of the factory does not run inspect again.
        const finished = task ? null : (project.finishedTasks ?? []).find((item) => item?.taskId === taskId) ?? null;
        const version = task ? `${task.status ?? ''}@${task.updatedAt ?? ''}` : `finished@${finished?.status ?? 'event-log'}@${finished?.finishedAt ?? ''}`;
        const key = `task\0${projectId}/${taskId}`;
        if (this.details.get(key)?.version === version) return this.details.get(key).value;
        if (!project.repositoryPath) return { projectId, taskId, version, details: null, error: { kind: 'repository-unresolved', message: 'The factory has no known repository path.' } };
        const reading = `${key}@${version}`;
        if (this.detailReads.has(reading)) return this.detailReads.get(reading);
        const pending = this.limit(async () => {
            try {
                const value = { projectId, taskId, version, details: parseTaskDetails(await this.sources.readTaskDetails({ repositoryPath: project.repositoryPath, taskId })), error: null };
                this.details.set(key, { version, value });
                return value;
            } catch (error) {
                return { projectId, taskId, version, details: null, error: sourceError('inspect-read', error) };
            }
        }).finally(() => this.detailReads.delete(reading));
        this.detailReads.set(reading, pending);
        return pending;
    }

    async projectEvents(project) {
        return this.projects.get(project.projectId) ?? this.readProjectEvents(project);
    }

    // Whether the factory knows a task: one the status document lists, one of
    // its finished tasks, or one its event log names. Nothing is read or
    // started for any other ID.
    async knowsTask(project, taskId) {
        if (!isTaskId(taskId)) return false;
        if ((project.tasks ?? []).some((task) => task?.taskId === taskId) || finishedTasks(project).some((task) => task.taskId === taskId)) return true;
        const entry = projectDataPath(project) ? await this.projectEvents(project) : null;
        return (entry?.events ?? []).some((event) => event?.taskId === taskId);
    }

    async getFactory(projectId) {
        const { snapshot, project } = await this.findProject(projectId);
        if (!project) return null;
        const status = { fetchedAt: snapshot.fetchedAt, stale: snapshot.stale, error: snapshot.error };
        // A direct link to an old record shows a notice; its log is not read.
        if (isOrphaned(project)) return { status, project, orphaned: true, events: null, history: [] };
        const entry = await this.projectEvents(project);
        return {
            status,
            project,
            events: { ...readState(entry), replayedStatuses: entry.replayedStatuses, recent: entry.events.slice(-50) },
            history: summarizeTasks(entry.events),
        };
    }

    async getTaskEvents(projectId, taskId) {
        const { project, orphaned } = await this.findLiveProject(projectId);
        if (!project) return null;
        if (orphaned) return { orphaned: true };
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
    // status document, { orphaned: true } for an old record without a repository).
    // Old records are never measured. Computed by the bridge from Read-FactoryEvents; the
    // status document only names the factories and the ledger statuses that
    // the replay is checked against. The bridge always computes the most weeks
    // and a request gets its last `weeks` of them. Concurrent requests share
    // one read, and a result is reused until the log or the status document
    // changes or metricsMaxAgeMs passes.
    async getMetrics({ weeks = 8, projectId = null } = {}) {
        const snapshot = await this.getStatus();
        const listed = snapshot.document?.projects ?? [];
        if (projectId !== null && listed.some((entry) => entry?.projectId === projectId && isOrphaned(entry))) return { orphaned: true };
        const projects = liveProjects(snapshot.document).filter((entry) => projectId === null || entry?.projectId === projectId);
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
        return { status, ...result, report: withTitles(sliceMetrics(result.report, weeks), projects) };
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

    // Every page of one task's conversation, from memory while it is fresh.
    wholeConversation(project, taskId, options) {
        const { projectId, repositoryPath } = project;
        return this.conversations.whole(`${projectId}\0${taskId}`,
            ({ offset, limit }) => this.sources.readConversation({ repositoryPath, taskId, offset, limit }), options);
    }

    // The page a link opens: the one that holds its message, cut from the same
    // whole read. An unknown message, or a whole read that failed, opens the start.
    async linkedPage(project, taskId, target, limit, read) {
        let whole = null;
        let error = null;
        try {
            whole = await this.wholeConversation(project, taskId, { urgent: true });
        } catch (failure) {
            error = sourceError('sessions-read', failure);
        }
        const index = whole ? locateMessage(whole.messages, target) : -1;
        if (index >= 0) {
            return { conversation: pageOf(whole, Math.floor(index / limit) * limit, limit), anchor: { ...target, found: true, message: whole.messages[index].anchor } };
        }
        const conversation = whole ? pageOf(whole, 0, limit) : await read(0);
        return { conversation, anchor: { ...target, found: false, message: null, ...(error ? { error } : {}) } };
    }

    // The last page: from a fresh whole read, else from the first page when it
    // is the whole conversation (kept for scrolling), else one more page read.
    async lastPage(project, taskId, limit, read) {
        const key = `${project.projectId}\0${taskId}`;
        const last = (total) => Math.max(0, Math.floor((total - 1) / limit) * limit);
        const cached = this.conversations.peek(key);
        if (cached && !cached.truncated) return pageOf(cached, last(cached.total), limit);
        const first = await this.sources.readConversation({ repositoryPath: project.repositoryPath, taskId, offset: 0, limit: FULL_PAGE });
        if (first?.paging?.nextOffset === null) {
            const whole = await readWholeConversation(null, { first, maxMessages: this.conversations.maxMessages });
            this.conversations.keep(key, whole);
            return pageOf(whole, last(whole.total), limit);
        }
        const total = first?.paging?.total;
        return read(Number.isInteger(total) ? last(total) : 0);
    }

    // `factory sessions` does not reconcile, so `factory status` runs first, at most once per throttle window.
    // target: { anchor } or { session, at } opens the page that holds that message; tail opens the last page.
    // A page that a fresh whole read holds comes from memory, without another `factory sessions` run.
    async getConversation(projectId, taskId, { offset = 0, limit = 100, target = null, tail = false } = {}) {
        const { project, orphaned } = await this.findLiveProject(projectId);
        if (!project) return null;
        if (orphaned) return { orphaned: true };
        const repositoryPath = project.repositoryPath;
        if (!repositoryPath) {
            return { projectId, taskId, conversation: null, problems: [], notices: [], reconcile: null, error: { kind: 'repository-unresolved', message: 'The factory has no known repository path; its sessions cannot be read.' } };
        }
        // Nothing is started for a task the factory does not know; a finished one opens too.
        if (!(await this.knowsTask(project, taskId))) return { unknownTask: true };
        const shared = await this.reconcileProject(projectId, repositoryPath);
        const reconcile = { ran: shared?.ran ?? false, at: new Date(this.reconciledAt.get(projectId)).toISOString(), error: shared?.error ?? null };
        const read = (from) => this.sources.readConversation({ repositoryPath, taskId, offset: from, limit });
        try {
            let conversation;
            let anchor = null;
            if (target) ({ conversation, anchor } = await this.linkedPage(project, taskId, target, limit, read));
            else if (tail) conversation = await this.lastPage(project, taskId, limit, read);
            else {
                const cached = this.conversations.peek(`${projectId}\0${taskId}`);
                conversation = cached && pageFits(cached, offset, limit) ? pageOf(cached, offset, limit) : await read(offset);
            }
            return { projectId, taskId, conversation, anchor, problems: conversationProblems(conversation), notices: conversationNotices(conversation), reconcile, error: null };
        } catch (error) {
            return { projectId, taskId, conversation: null, problems: [], notices: [], reconcile, error: sourceError('sessions-read', error) };
        }
    }

    // One search job per factory (and per searched task): it reconciles once,
    // reads each task once and holds what it read until it is done and for
    // searchFreshMs after. Asking again while it runs, or with another query,
    // reuses it, so reads that together outlast the store's lifetime still
    // complete, and a repeat neither reconciles nor queues reads again.
    searchJob(project, taskId, ids) {
        const key = (id) => `${project.projectId}\0${id ?? ''}`;
        const usable = (job) => job && ids.every((id) => job.ids.includes(id)) &&
            (job.finishedAt === null || this.now() - job.finishedAt < this.searchFreshMs);
        const own = this.searchJobs.get(key(taskId));
        if (usable(own)) return own;
        const all = taskId === null ? null : this.searchJobs.get(key(null));
        if (usable(all)) return all;
        const job = { ids, settled: new Map(), finishedAt: null, reconcile: null };
        job.reconciled = this.reconcileProject(project.projectId, project.repositoryPath).then((result) => { job.reconcile = result; });
        job.done = job.reconciled.then(() => Promise.all(ids.map((id) => this.wholeConversation(project, id).then(
            (whole) => job.settled.set(id, { whole, memo: null }),
            (error) => job.settled.set(id, { error: sourceError('sessions-read', error) }))))).then(() => {
            job.finishedAt = this.now();
            const timer = setTimeout(() => { if (this.searchJobs.get(key(taskId)) === job) this.searchJobs.delete(key(taskId)); }, this.searchFreshMs);
            timer.unref?.();
        });
        this.searchJobs.delete(key(taskId));
        this.searchJobs.set(key(taskId), job);
        // Bounded: the oldest finished jobs let go of what they hold.
        for (const [name, held] of this.searchJobs) {
            if (this.searchJobs.size <= this.searchJobsMax) break;
            if (held.finishedAt !== null) this.searchJobs.delete(name);
        }
        return job;
    }

    // Literal search over whole conversations: one task the factory knows, or
    // every unfinished task of the status document and its SEARCH_FINISHED
    // most recently finished ones. The answer names each task it searched.
    // Reads that outlast the budget keep running in the search job, so asking
    // again finds them there.
    async search(projectId, { query, taskId = null, offset = 0, limit = 20, budgetMs = this.searchBudgetMs }) {
        const { project, orphaned } = await this.findLiveProject(projectId);
        if (!project) return null;
        if (orphaned) return { orphaned: true };
        const titles = new Map();
        for (const task of [...finishedTasks(project), ...(project.tasks ?? [])]) if (isTaskId(task?.taskId)) titles.set(task.taskId, { title: task.title ?? null, finished: !(project.tasks ?? []).includes(task) });
        const listed = [...new Set([...(project.tasks ?? []).map((task) => task?.taskId).filter(isTaskId), ...finishedTasks(project).slice(0, SEARCH_FINISHED).map((task) => task.taskId)])];
        if (taskId !== null && !(await this.knowsTask(project, taskId))) return { unknownTask: true };
        const answer = (fields) => ({ projectId, query, taskId, results: [], paging: { offset, limit, returned: 0, total: 0, nextOffset: null }, tasks: [], complete: true, error: null, ...fields });
        if (!project.repositoryPath) {
            return answer({ error: { kind: 'repository-unresolved', message: 'The factory has no known repository path; its sessions cannot be read.' } });
        }
        const ids = taskId !== null ? [taskId] : listed;
        // A factory with no tasks has nothing to reconcile or read.
        if (!ids.length) return answer({});
        const job = this.searchJob(project, taskId, ids);
        await job.reconciled;
        let timer;
        await Promise.race([job.done, new Promise((resolve) => { timer = setTimeout(resolve, budgetMs); timer.unref?.(); })]);
        clearTimeout(timer);
        const tasks = [];
        const matches = [];
        for (const id of ids) {
            const read = job.settled.get(id);
            const named = { taskId: id, title: titles.get(id)?.title ?? null, finished: titles.get(id)?.finished ?? null };
            if (!read) { tasks.push({ ...named, state: 'pending' }); continue; }
            if (read.error) { tasks.push({ ...named, state: 'error', error: read.error }); continue; }
            // Repeats and later pages of one query reuse its matches.
            if (read.memo?.query !== query) read.memo = { query, matches: findMatches(read.whole.messages, query) };
            const found = read.memo.matches;
            tasks.push({ ...named, state: 'searched', messages: read.whole.total, truncated: read.whole.truncated, matches: found.length, problems: conversationProblems(read.whole.meta).length });
            for (const match of found) matches.push({ id, match, messages: read.whole.messages });
        }
        const results = matches.slice(offset, offset + limit).map(({ id, match, messages }) => ({ taskId: id, ...describeMatch(messages, match, query) }));
        const next = offset + results.length;
        return answer({
            results, tasks, complete: tasks.every((task) => task.state !== 'pending'), reconcileError: job.reconcile?.error ?? null,
            paging: { offset, limit, returned: results.length, total: matches.length, nextOffset: next < matches.length ? next : null },
        });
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
        const projects = liveProjects(this.status.document);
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
        for (const project of liveProjects(this.status.document)) {
            if (eventsChanged(project)) await this.readProjectEvents(project);
        }
        if (!statusRead) return;
        await statusRead;
        // A factory the status read just found gets its first event read now.
        for (const project of liveProjects(this.status.document)) {
            if (!this.projects.has(project.projectId)) await this.readProjectEvents(project);
        }
    }

    async close() {
        this.setActive(false);
        for (const timer of this.questionTimers.values()) clearTimeout(timer);
        this.questionTimers.clear();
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

// The bridge names a factory by its folder name; the report shows its status title.
function withTitles(report, projects) {
    if (!Array.isArray(report?.factories)) return report;
    const byId = new Map(projects.map((project) => [project?.projectId, project]));
    return { ...report, factories: report.factories.map((factory) => {
        const project = byId.get(factory?.projectId);
        return { ...factory, title: (project && factoryTitle(project)) || factory?.name || factory?.projectId, name: project?.name || factory?.name || null };
    }) };
}

export function readState(entry) {
    return {
        complete: entry.complete, passes: entry.passes, gaps: entry.gaps, error: entry.error,
        count: entry.events.length, lastSeq: lastSequence(entry.events),
        readAt: entry.readAt && new Date(entry.readAt).toISOString(),
    };
}
