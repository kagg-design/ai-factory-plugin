// The console's two writes: an answer to an open question record and a GO or
// reject decision. Each one reads again what it acts on, refuses anything that
// is not exactly what the operator was shown, and runs one existing factory
// command through `sources`. Each returns { status, body } for the response.

import { checkAnswerBody, checkDecisionBody, decisionVersion, isDecisionTask, isRecordId } from './answers.js';
import { checkQuestionList, isOrphaned, isTaskId } from './contracts.js';

const refuse = (status, kind, message, extra = {}) => ({ status, body: { error: { kind, message, ...extra } } });

export function createActions({ readModel, sources }) {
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
        if (!isTaskId(taskId)) return refuse(400, 'task-id', 'A task ID starts with a letter or digit and has only letters, digits, dots, underscores and hyphens.');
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

    return { answer, decide };
}
