import assert from 'node:assert/strict';
import test from 'node:test';
import { ageSince, aiWaiting, eventLabel, failureOf, formatAge, groupTasks, localDateTime, operatorWaiting, schedulerView, taskDetailRows } from '../ui/src/tasks.js';
import { fixture } from './fixtures.js';

const STATUS = fixture('status-v1.json');
const example = () => structuredClone(STATUS.projects.find((project) => project.projectId === 'example-0a1b2c3d'));
const ids = (list) => list.map((task) => task.taskId);

test('the waiting-for-operator count is the number of rows the waiting section shows', () => {
    const counts = Object.fromEntries(STATUS.projects.filter((project) => project.ok).map((project) => [project.projectId, operatorWaiting(project)]));
    assert.deepEqual(counts['example-0a1b2c3d'], { total: 1, byType: [{ type: 'go', label: 'GO', count: 1 }] });
    assert.deepEqual(counts['quiet-11223344'], { total: 0, byType: [] });
    const machineTotal = Object.values(counts).reduce((sum, value) => sum + value.total, 0);
    assert.equal(machineTotal, STATUS.machine.operatorItems);

    const project = example();
    project.operatorItems.push(
        { type: 'question', taskId: 'T-50' }, { type: 'my-call', taskId: 'T-51' }, { type: 'failed', taskId: 'T-52' },
        { type: 'scheduler', taskId: null }, { type: 'question', taskId: 'T-53' }, { type: 'blocked', taskId: 'T-54' }, { type: 'review', taskId: 'T-55' },
    );
    project.counts.operatorItems = 8;
    const waiting = operatorWaiting(project);
    assert.equal(waiting.total, 8);
    assert.deepEqual(waiting.byType.map((entry) => [entry.label, entry.count]),
        [['Questions', 2], ['Review', 1], ['GO', 1], ['MY CALL', 1], ['Blocked', 1], ['Failed', 1], ['scheduler', 1]]);
    assert.equal(waiting.total, groupTasks(project).waiting.length);
});

test('an operator item without a waiting task is a row of its own, so the count matches the section', () => {
    const project = example();
    project.operatorItems.push(
        { type: 'blocked', kind: 'orchestrator-attention', taskId: null, title: '', reason: 'no live Claude consumer', command: 'factory restart', since: '2026-12-17T15:20:00Z' },
        { type: 'review', kind: 'awaiting-review', taskId: 'T-42', reason: 'second item of a waiting task' },
        { type: 'failed', kind: 'pr-failed', taskId: '9221713007953041', title: 'Old fix', reason: 'Checks failed', command: 'factory retry 9221713007953041' },
        { type: 'review', taskId: '9221713007953041', reason: 'second item of an unlisted task' });
    project.counts.operatorItems = 5;
    const groups = groupTasks(project, [], { statusAt: STATUS.generatedAt });
    assert.deepEqual(groups.waiting.map((task) => [task.taskId, task.source, task.waitsFor.label]), [['T-42', 'status', 'GO'], [null, 'item', 'Blocked'], ['9221713007953041', 'item', 'Failed']]);
    assert.deepEqual([groups.waiting[1].waitsFor.reason, groups.waiting[1].command], ['no live Claude consumer', 'factory restart']);
    assert.equal(groups.waiting[2].title, 'Old fix');
    const waiting = operatorWaiting(project);
    assert.equal(waiting.total, 3, 'the count is the rows, not the five items');
    assert.deepEqual(waiting.byType.map((entry) => [entry.label, entry.count]), [['GO', 1], ['Blocked', 1], ['Failed', 1]], 'the badges count the same rows');
});

test('tasks are grouped into running with stage, waiting for the operator and queued', () => {
    const project = example();
    project.tasks.push(
        { taskId: 'T-60', title: 'Queued one', status: 'queued', stage: 'queued', waitingOn: 'capacity', owner: 'factory' },
        { taskId: 'T-61', title: 'Held one', status: 'held', stage: 'held', waitingOn: 'held', owner: 'none' },
        { taskId: 'T-62', title: 'Failed one', status: 'failed', stage: 'failed', waitingOn: 'failed', owner: 'orchestrator', updatedAt: '2026-12-17T15:20:00Z' },
        { taskId: 'T-63', title: 'Review runs', status: 'awaiting-review', stage: 'review-pending', waitingOn: 'automatic-review', owner: 'factory' },
    );
    const groups = groupTasks(project, [], { statusAt: STATUS.generatedAt });
    assert.deepEqual(ids(groups.waiting), ['T-42']);
    assert.equal(groups.waiting[0].waitsFor.label, 'GO');
    assert.equal(groups.waiting[0].waitsFor.reason, "Waiting for the operator's go decision.");
    assert.deepEqual(ids(groups.running), ['T-43', 'T-63']);
    assert.equal(groups.running[0].stage, 'running');
    assert.equal(groups.running[1].stage, 'review-pending');
    assert.deepEqual(ids(groups.queued), ['T-60']);
    assert.deepEqual(ids(groups.parked), ['T-61']);
    assert.deepEqual(ids(groups.failed), ['T-62'], 'a failed task the ledger holds is not finished');
    assert.deepEqual(ids(groups.finished), []);
    assert.deepEqual(groupTasks(STATUS.projects.find((project) => project.projectId === 'broken-0badf00d')), { running: [], waiting: [], ai: [], closing: [], failed: [], queued: [], parked: [], finished: [] }, 'an unreadable factory has no tasks');
});

test('a task waiting on the orchestrator or CI is its own group, with its reason', () => {
    const project = example();
    project.tasks.push(
        { taskId: 'T-64', title: 'Blocked one', status: 'running', stage: 'running', waitingOn: 'blocked', owner: 'orchestrator', reason: 'stalled launch' },
        { taskId: 'T-65', title: 'No reviewer', status: 'awaiting-review', stage: 'awaiting-review', waitingOn: 'review', owner: 'orchestrator' },
        { taskId: 'T-66', title: 'Checks run', status: 'pr-checks', stage: 'pr-checks', waitingOn: 'ci', owner: 'ci', stateText: 'PR checks are running' },
    );
    project.orchestratorItems.push({ type: 'review', kind: 'awaiting-review', taskId: 'T-65', reason: 'No reviewer has taken the review.', since: '2026-12-17T15:05:00Z' });
    const groups = groupTasks(project, [], { statusAt: STATUS.generatedAt });
    assert.deepEqual(ids(groups.ai), ['T-64', 'T-65', 'T-66', 'T-43'], 'the AI item of a running task has a row here too');
    assert.deepEqual(ids(groups.running), ['T-43'], 'a task its worker runs stays running');
    assert.deepEqual([groups.ai[3].source, groups.ai[3].title, groups.ai[3].action.reason, groups.ai[3].status], ['item', 'Fix import', 'The worker asked a question.', 'running']);
    assert.equal(groups.ai[1].action.reason, 'No reviewer has taken the review.');
    assert.equal(groups.ai[1].action.type, 'review');
    assert.equal(groups.ai[0].reason, 'stalled launch');
    assert.equal(groups.ai[2].action, null);
});

test('done tasks come from the event log, newest first and bounded', () => {
    const history = Array.from({ length: 14 }, (_, index) => ({
        taskId: `D-${index}`, status: index === 3 ? 'removed' : 'done', lastAt: `2026-12-17T1${index < 10 ? 0 : 1}:${String(index).padStart(2, '0')}:00Z`, firstAt: '2026-12-17T09:00:00Z',
    }));
    history.push({ taskId: 'T-42', status: 'awaiting-review', lastAt: '2026-12-17T15:00:00Z' });
    history.push({ taskId: 'OLD', status: 'running', lastAt: '2026-12-16T10:00:00Z' });
    const groups = groupTasks(example(), history, { statusAt: STATUS.generatedAt });
    assert.equal(groups.finished.length, 10);
    assert.deepEqual(ids(groups.finished).slice(0, 3), ['D-13', 'D-12', 'D-11']);
    assert.ok(!ids(groups.running).includes('OLD'), 'an old unfinished event of an unlisted task is not shown as running');
    assert.deepEqual(ids(groups.waiting), ['T-42'], 'an event older than the status read does not move a task');
});

test('a finished task is named from the finished list and is never said to wait for the status read', () => {
    const project = example();
    project.finishedTasks = [
        { taskId: '9221713007953041', title: 'Ship the export', status: 'done', finishedAt: '2026-12-15T10:00:00Z' },
        { taskId: 'local:20261201-101010-0a0b0c0d', title: 'Archived one', status: 'rejected', finishedAt: '2026-12-01T10:00:00Z' },
    ];
    const history = [{ taskId: '9221713007953041', status: 'done', lastAt: '2026-12-15T10:00:00Z', firstAt: '2026-12-15T09:00:00Z' }];
    const groups = groupTasks(project, history, { statusAt: STATUS.generatedAt });
    assert.deepEqual(groups.finished.map((task) => [task.taskId, task.title, task.status, task.source]), [
        ['9221713007953041', 'Ship the export', 'done', 'events'], ['local:20261201-101010-0a0b0c0d', 'Archived one', 'rejected', 'finished']]);
});

test('a failed task the status document lists stays after ten newer done tasks', () => {
    const project = example();
    project.tasks.push({ taskId: 'T-62', title: 'Failed one', status: 'failed', stage: 'failed', waitingOn: 'failed', owner: 'orchestrator', updatedAt: '2026-12-17T08:00:00Z' });
    const history = Array.from({ length: 12 }, (_, index) => ({
        taskId: `D-${index}`, status: 'done', lastAt: `2026-12-17T1${index < 10 ? 0 : 1}:${String(index).padStart(2, '0')}:00Z`, firstAt: '2026-12-17T09:00:00Z',
    }));
    const groups = groupTasks(project, history, { statusAt: STATUS.generatedAt });
    assert.equal(groups.finished.length, 10, 'ten from the event log');
    assert.deepEqual(ids(groups.failed), ['T-62'], 'the listed failed task is never cut');
    assert.ok(!ids(groups.finished).includes('D-0') && !ids(groups.finished).includes('D-1'), 'only event-only entries are cut');
});

test('every AI action has a row, and a failed task says why and what to do', () => {
    const project = example();
    project.tasks.push({ taskId: '9221713007953042', title: 'Dashboard and division roll-up: thousands of queries per page', status: 'failed', stage: 'failed', waitingOn: 'failed', owner: 'orchestrator',
        stateText: 'worker failed', reason: 'Tests failed: 3 of 120.', nextAction: 'factory retry 9221713007953042', updatedAt: '2026-12-17T15:00:00Z' });
    project.orchestratorItems.push(
        { type: 'failed', kind: 'failed', taskId: '9221713007953042', title: 'Dashboard and division roll-up: thousands of queries per page', reason: 'The worker reported failure.', command: 'factory retry 9221713007953042', since: '2026-12-17T15:00:00Z' },
        { type: 'scheduler', kind: 'orchestrator-attention', taskId: null, title: 'Factory', reason: 'no live Claude consumer', command: 'factory restart', since: '2026-12-17T15:20:00Z' },
        { type: 'ci', kind: 'ci-monitor', taskId: '9221713007953042', reason: 'a second item of the same task' });
    project.counts.orchestratorItems = 4;
    const groups = groupTasks(project, [], { statusAt: STATUS.generatedAt });
    assert.deepEqual(groups.ai.map((task) => [task.taskId, task.action.reason, task.action.command]), [
        ['T-43', 'The worker asked a question.', null], ['9221713007953042', 'The worker reported failure.', 'factory retry 9221713007953042'], [null, 'no live Claude consumer', 'factory restart']]);
    assert.equal(aiWaiting(project), 3, 'the count is the rows of the section, one per task');
    assert.deepEqual(ids(groups.failed), ['9221713007953042']);
    assert.ok(!ids(groups.finished).includes('9221713007953042'), 'a failed task is not listed among the finished ones');
    assert.deepEqual(failureOf(groups.failed[0]), { reason: 'Tests failed: 3 of 120.', command: 'factory retry 9221713007953042' });
    assert.deepEqual(failureOf({ taskId: 'T-9', reason: null, stateText: null, action: { reason: 'Review failed.', command: null }, nextAction: null }), { reason: 'Review failed.', command: 'factory inspect T-9' });
    assert.equal(aiWaiting(STATUS.projects.find((entry) => entry.projectId === 'quiet-11223344')), 0);
});

test('a done task that waits only for its report or source completion is not in progress', () => {
    const project = example();
    const before = aiWaiting(project);
    project.finishedTasks = [{ taskId: 'P-1', title: 'Shipped', status: 'done', finishedAt: '2026-12-17T14:00:00Z' }];
    project.orchestratorItems.push(
        { type: 'production-report', kind: 'production-report', taskId: 'P-1', title: 'Shipped', reason: 'Post the report.', command: 'factory source reports' },
        { type: 'source-completion', kind: 'source-completion', taskId: 'P-2', title: 'Closed out', reason: 'Complete the source.', command: 'factory source list' },
        { type: 'source-completion', kind: 'source-completion', taskId: 'T-42', reason: 'still unfinished here' });
    const groups = groupTasks(project, [], { statusAt: STATUS.generatedAt });
    assert.deepEqual(groups.closing.map((task) => [task.taskId, task.label, task.action.command]), [['P-1', 'report pending', 'factory source reports'], ['P-2', 'source completion pending', 'factory source list']]);
    assert.deepEqual(ids(groups.finished), ['P-1'], 'the finished list keeps it too');
    assert.equal(aiWaiting(project), before + 1, 'only the item of the unfinished task counts as AI work');
});

test('an event newer than the status read shows a task the status has not caught up with', () => {
    const history = [
        { taskId: 'T-44', status: 'queued', lastAt: '2026-12-17T15:25:30Z', firstAt: '2026-12-17T15:25:30Z' },
        { taskId: 'T-43', status: 'done', lastAt: '2026-12-17T15:25:31Z' },
        { taskId: 'T-42', status: 'approved', lastAt: '2026-12-17T15:25:32Z' },
    ];
    const groups = groupTasks(example(), history, { statusAt: STATUS.generatedAt });
    assert.deepEqual(ids(groups.queued), ['T-44']);
    assert.equal(groups.queued[0].source, 'events');
    assert.deepEqual(ids(groups.finished), ['T-43']);
    assert.equal(groups.finished[0].title, 'Fix import', 'the title stays from the status document');
    assert.equal(groups.waiting[0].replayed, 'approved', 'a newer status from events is shown next to the saved one');
});

test('a task card opens its state, reason, commit, branch, worktree and review verdict', () => {
    const [waiting] = groupTasks(example(), [], { statusAt: STATUS.generatedAt }).waiting;
    assert.deepEqual(taskDetailRows(waiting), [['State', 'approved review is waiting for your go decision (awaiting-review)'],
        ['Reason', "Waiting for the operator's go decision."], ['Next', 'factory go T-42']], 'before factory inspect answers, the status document alone');
    const details = { state: 'approved (awaiting-review)', reason: 'other', branch: 'factory-worker/t-42', commit: '0123abc', worktree: 'C:\\w\\t-42', review: 'approved', reviewSummary: 'Fine', reviewFailed: null };
    assert.deepEqual(taskDetailRows(waiting, details).map(([label]) => label), ['State', 'Reason', 'Next', 'Commit', 'Branch', 'Worktree', 'Review', 'Review summary']);
    assert.equal(taskDetailRows(waiting, details)[0][1], 'approved (awaiting-review)', 'inspect names the state');
    assert.equal(taskDetailRows(waiting, { ...details, reviewFailed: 'reviewer timed out' }).find(([label]) => label === 'Review')[1], 'failed: reviewer timed out');
    assert.deepEqual(taskDetailRows({ taskId: 'D-1', status: 'done' }), [['State', '(done)']]);
});

test('ages read as short phrases', () => {
    assert.equal(formatAge(42), '42 s');
    assert.equal(formatAge(8722), '2 h 25 min');
    assert.equal(formatAge(7200), '2 h');
    assert.equal(formatAge(105922), '1 d 5 h');
    assert.equal(formatAge(null), null);
    assert.equal(ageSince('2026-12-17T15:00:00Z', Date.parse('2026-12-17T15:25:22Z')), '25 min');
    assert.equal(ageSince('not a time'), null);
});

test('event types read as words, read times as local time, and a dead scheduler without work is not an alarm', () => {
    assert.equal(eventLabel('task.baseline'), 'Task baseline');
    assert.equal(eventLabel('worker-session.started'), 'Worker session started');
    assert.equal(eventLabel(null), 'Event');
    const at = '2026-12-21T14:12:41.2630000Z';
    assert.equal(localDateTime(at), new Date(Date.parse(at)).toLocaleString([], { dateStyle: 'medium', timeStyle: 'medium' }));
    assert.notEqual(localDateTime(at), at);
    assert.equal(localDateTime('not a time'), 'not a time');
    const dead = (actionRequired, nativeRunnable) => ({ scheduler: { health: 'dead', actionRequired, summary: 'native dead (no process; saved status failed)' }, counts: { nativeRunnable } });
    assert.deepEqual(schedulerView(dead(false, 0)), { status: 'stopped', label: 'stopped, nothing to do', summary: 'native dead (no process; saved status failed)' });
    assert.deepEqual(schedulerView(dead(true, 2)), { status: 'dead', label: 'dead', summary: 'native dead (no process; saved status failed)' });
    assert.equal(schedulerView(dead(false, 1)).status, 'dead', 'runnable work keeps it red');
    assert.equal(schedulerView({ scheduler: { health: 'healthy', summary: 'native sleeping' } }).label, 'healthy');
    assert.equal(schedulerView({}).status, null);
});
