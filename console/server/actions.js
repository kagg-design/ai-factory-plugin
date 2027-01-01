// The console's writes: an answer to an open question record, a GO or reject
// decision, and the removal of an old factory record. Each one reads again what
// it acts on, refuses anything that is not exactly what the operator was shown,
// and runs one existing factory command through `sources`. Each returns
// { status, body } for the response.

import { checkAnswerBody, checkDecisionBody, decisionVersion, isDecisionTask, isRecordId } from './answers.js';
import { checkQuestionList, isOrphaned, isProjectId, isRecentWrite, isTaskId, recordCopies, TASK_ID_RULE } from './contracts.js';

const refuse = (status, kind, message, extra = {}) => ({ status, body: { error: { kind, message, ...extra } } });

export function createActions({ readModel, sources, log = () => {} }) {
    const running = new Set();

    async function localFactory(projectId) {
        const { project } = await readModel.findProject(projectId);
        // The status document lists only the factories of this machine.
        if (!project) return { refusal: refuse(404, 'unknown-project', `Factory '${projectId}' is not in the status document of this machine.`) };
        if (isOrphaned(project)) return { refusal: refuse(409, 'orphaned', `Factory '${projectId}' is an old factory record without a repository; nothing is sent to it.`) };
        if (!project.ok || !project.repositoryPath) return { refusal: refuse(409, 'repository-unresolved', `Factory '${projectId}' has no known repository path; decide in the factory.`) };
        return { project };
    }

    // One request per item at a time: a second click waits for nothing and is
    // refused. An outcome with `hold` keeps the item busy until hold settles.
    async function exclusive(key, run) {
        if (running.has(key)) return refuse(409, 'in-progress', 'An earlier request for this item is still running.');
        running.add(key);
        let hold = null;
        try {
            const { hold: kept = null, ...outcome } = await run();
            hold = kept;
            return outcome;
        } finally {
            if (hold) hold.finally(() => running.delete(key));
            else running.delete(key);
        }
    }

    // A write is never killed on its timeout, since it may already have reached
    // the worker: the item stays busy until the command exits, and the inbox
    // reads the factory again then.
    function stillRunning(error, projectId, what) {
        if (error?.kind !== 'timeout' || !error.exited) return null;
        const hold = error.exited.then(() => {
            readModel.questionsChanged(projectId);
            return readModel.refreshStatus().catch(() => null);
        });
        return { status: 202, hold, body: { running: true, message: `${what} is still running. The inbox updates when it finishes; do not send it again.` } };
    }

    function cliRefusal(error) {
        if (error?.kind !== 'cli') throw error;
        return refuse(409, 'cli', error.message, { exitCode: error.exitCode });
    }

    async function answer(projectId, recordId, body) {
        if (!isRecordId(recordId)) return refuse(400, 'record-id', 'A record ID is qr- and 16 lower-case hexadecimal characters.');
        const { project, refusal } = await localFactory(projectId);
        if (refusal) return refusal;
        const repositoryPath = project.repositoryPath;
        return exclusive(`${projectId}/${recordId}`, async () => {
            const list = await sources.readQuestions({ repositoryPath, all: true });
            const problem = checkQuestionList(list, projectId);
            if (problem) return refuse(409, problem.kind, problem.message);
            const record = list.records.find((item) => item?.id === recordId);
            if (!record) return refuse(404, 'unknown-record', `Factory '${projectId}' has no question record ${recordId}.`);
            if (record.projectId !== projectId) return refuse(403, 'ownership', `Question record ${recordId} belongs to factory '${record.projectId}'.`);
            if (record.status !== 'open') {
                return refuse(409, 'record-closed', `Question record ${recordId} is ${record.status}; it can no longer be answered.`, { recordStatus: record.status, closeReason: record.closeReason ?? null });
            }
            const checked = checkAnswerBody(body, record);
            if (!checked.ok) return refuse(checked.status, checked.kind, checked.message);
            if (checked.expectedVersion !== String(record.updatedAt ?? '')) {
                return refuse(409, 'changed', 'The questions changed after they were shown; read them again before answering.', { version: String(record.updatedAt ?? '') });
            }
            if (record.answerable === false) return refuse(409, 'not-answerable', record.blocker || 'The record cannot be answered now.');
            let result;
            try {
                result = await sources.answerQuestion({ repositoryPath, recordId, answers: checked.answers, note: checked.note });
            } catch (error) {
                readModel.questionsChanged(projectId);
                return stillRunning(error, projectId, 'factory question answer') ?? cliRefusal(error);
            }
            const after = await sources.readQuestions({ repositoryPath, all: true }).catch(() => null);
            // The inbox shows this read at once instead of waiting for its next one.
            readModel.questionsChanged(projectId, after);
            const fresh = checkQuestionList(after, projectId) ? null : after.records.find((item) => item?.id === recordId) ?? null;
            return { status: 200, body: { result, record: fresh } };
        });
    }

    async function decide(projectId, taskId, body) {
        if (!isTaskId(taskId)) return refuse(400, 'task-id', TASK_ID_RULE);
        const checked = checkDecisionBody(body);
        if (!checked.ok) return refuse(checked.status, checked.kind, checked.message);
        // The lock comes first, as in answer: a second click cannot pass the checks
        // while the first decision runs.
        return exclusive(`${projectId}/task/${taskId}`, async () => {
            // A GO approves what the factory holds now: read the status again first.
            await readModel.refreshStatus();
            const { project, refusal } = await localFactory(projectId);
            if (refusal) return refusal;
            const task = (project.tasks ?? []).find((item) => item?.taskId === taskId);
            if (!task) return refuse(404, 'unknown-task', `Task '${taskId}' is not in the status document of '${projectId}'.`);
            if (!isDecisionTask(task)) return refuse(409, 'not-waiting', `Task '${taskId}' no longer waits for GO or MY CALL (${task.stage}).`);
            if (decisionVersion(task) !== checked.expectedVersion) {
                return refuse(409, 'changed', 'The task changed after it was shown; read it again before deciding.', { version: decisionVersion(task) });
            }
            let result;
            try {
                result = await sources.decideTask({ repositoryPath: project.repositoryPath, taskId, decision: checked.decision, reason: checked.reason });
            } catch (error) {
                return stillRunning(error, projectId, `factory ${checked.decision}`) ?? cliRefusal(error);
            } finally {
                readModel.questionsChanged(projectId);
            }
            const snapshot = await readModel.refreshStatus();
            const after = (snapshot.document?.projects ?? []).find((entry) => entry?.projectId === projectId);
            return { status: 200, body: { result, task: (after?.tasks ?? []).find((item) => item?.taskId === taskId) ?? null } };
        });
    }

    // body { folder, copies?, force?, pluginRuntimeFolders? }: the runtime folder
    // the operator confirmed, exactly as the console showed it; every folder of
    // the record when it has copies in other runtime homes; force when the
    // confirmation said a copy was written in the last 7 days; and every folder
    // in a plugin checkout's runtime folder, which a second confirmation named.
    // `factory purge record` checks again that each folder is old and idle, and
    // removes only exactly those folders.
    const strings = (value) => value === undefined || (Array.isArray(value) && value.every((item) => typeof item === 'string'));
    const sameList = (shown, expected) => shown.length === expected.length && shown.every((item, index) => item === expected[index]);
    async function removeRecord(projectId, body) {
        if (!isProjectId(projectId)) return refuse(400, 'project-id', 'A factory ID starts with a letter or digit and has only letters, digits, dots, underscores and hyphens.');
        const valid = body !== null && typeof body === 'object' && !Array.isArray(body) && Object.keys(body).every((key) => ['folder', 'copies', 'force', 'pluginRuntimeFolders'].includes(key)) &&
            typeof body.folder === 'string' && strings(body.copies) && strings(body.pluginRuntimeFolders) && (body.force === undefined || typeof body.force === 'boolean');
        if (!valid) return refuse(400, 'body', 'The body is { "folder": "<the runtime folder shown>", "copies": [<every folder shown>], "force": <true when it was written recently>, "pluginRuntimeFolders": [<every folder in a plugin checkout, confirmed>] }.');
        return exclusive(`${projectId}/record`, async () => {
            await readModel.refreshStatus();
            const { snapshot, project } = await readModel.findProject(projectId);
            if (!project) return refuse(404, 'unknown-project', `Factory '${projectId}' is not in the status document of this machine.`);
            if (!isOrphaned(project)) return refuse(409, 'not-orphaned', `Factory '${projectId}' is not an old factory record without a repository; nothing is removed.`);
            const copies = recordCopies(snapshot.document, project);
            const folders = copies.map((copy) => copy.folder);
            const [folder] = folders;
            if (!folder || folders.includes(null) || body.folder !== folder || !sameList(body.copies ?? [body.folder], folders)) {
                return refuse(409, 'changed', 'The runtime folders are not the ones shown; read the record again before removing it.', { folder, copies: folders });
            }
            // Only a check in PowerShell can tell that such a session ended.
            if (copies.some((copy) => copy.recordedActive)) {
                return refuse(409, 'recorded-active', 'A task or session of this record is still recorded as active, so the console does not remove it. Check that no session still works on it, then remove it from PowerShell with the command shown, which includes -Force.');
            }
            // Recent when any copy is: factory purge record checks every copy.
            const recent = copies.filter((copy) => isRecentWrite(copy.stateWrittenAt));
            if (recent.length && body.force !== true) {
                const when = recent.map((copy) => `${copy.folder} at ${copy.stateWrittenAt}`).join('; ');
                return refuse(409, 'recent', `Its state was written within 7 days (${when}), so it may still be a live factory: an unknown or missing repository does not prove it is old. Confirm the removal with that warning.`, { stateWrittenAt: recent[0].stateWrittenAt, recent: recent.map((copy) => copy.folder) });
            }
            const pluginFolders = copies.filter((copy) => copy.pluginRuntime).map((copy) => copy.folder);
            if (!sameList(body.pluginRuntimeFolders ?? [], pluginFolders)) {
                return refuse(409, 'plugin-runtime', `${pluginFolders.join('; ')} ${pluginFolders.length > 1 ? 'are' : 'is'} in the runtime folder of a plugin checkout, which the plugin's repository protects. Confirm ${pluginFolders.length > 1 ? 'those folders' : 'that folder'} by name.`, { pluginRuntimeFolders: pluginFolders });
            }
            let result;
            try {
                result = await sources.removeRecord({ projectId, folders, allCopies: folders.length > 1, force: recent.length > 0, includePluginRuntime: pluginFolders.length > 0 });
            } catch (error) {
                log(`removing old factory record ${projectId} failed: ${error.message}`);
                const running = error?.kind === 'timeout' && error.exited
                    ? { status: 202, hold: error.exited.then(() => readModel.refreshStatus().catch(() => null)), body: { running: true, message: 'factory purge record is still running. The overview updates when it finishes; do not send it again.' } }
                    : null;
                return running ?? cliRefusal(error);
            }
            log(`removed old factory record ${projectId} (${folders.join(', ')})`);
            await readModel.refreshStatus().catch(() => null);
            return { status: 200, body: { result } };
        });
    }

    return { answer, decide, removeRecord };
}
