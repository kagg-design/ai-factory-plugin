import assert from 'node:assert/strict';
import test from 'node:test';
import { ageSince, formatAge, groupTasks, operatorWaiting } from '../ui/src/tasks.js';
import { fixture } from './fixtures.js';

const STATUS = fixture('status-v1.json');
const example = () => structuredClone(STATUS.projects.find((project) => project.projectId === 'example-0a1b2c3d'));
const ids = (list) => list.map((task) => task.taskId);

test('the waiting-for-operator count is the one the status document reports', () => {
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
    assert.deepEqual(ids(groups.finished), ['T-62']);
    assert.deepEqual(groupTasks(STATUS.projects.find((project) => project.projectId === 'broken-0badf00d')), { running: [], waiting: [], ai: [], queued: [], parked: [], finished: [] }, 'an unreadable factory has no tasks');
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
    assert.deepEqual(ids(groups.ai), ['T-64', 'T-65', 'T-66']);
    assert.deepEqual(ids(groups.running), ['T-43'], 'a task its worker runs stays running');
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

test('a failed task the status document lists stays after ten newer done tasks', () => {
    const project = example();
    project.tasks.push({ taskId: 'T-62', title: 'Failed one', status: 'failed', stage: 'failed', waitingOn: 'failed', owner: 'orchestrator', updatedAt: '2026-12-17T08:00:00Z' });
    const history = Array.from({ length: 12 }, (_, index) => ({
        taskId: `D-${index}`, status: 'done', lastAt: `2026-12-17T1${index < 10 ? 0 : 1}:${String(index).padStart(2, '0')}:00Z`, firstAt: '2026-12-17T09:00:00Z',
    }));
    const groups = groupTasks(project, history, { statusAt: STATUS.generatedAt });
    assert.equal(groups.finished.length, 11, 'ten from the event log, and the listed task');
    assert.equal(ids(groups.finished).at(-1), 'T-62', 'the listed task keeps its place by time');
    assert.ok(!ids(groups.finished).includes('D-0') && !ids(groups.finished).includes('D-1'), 'only event-only entries are cut');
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

test('ages read as short phrases', () => {
    assert.equal(formatAge(42), '42 s');
    assert.equal(formatAge(8722), '2 h 25 min');
    assert.equal(formatAge(7200), '2 h');
    assert.equal(formatAge(105922), '1 d 5 h');
    assert.equal(formatAge(null), null);
    assert.equal(ageSince('2026-12-17T15:00:00Z', Date.parse('2026-12-17T15:25:22Z')), '25 min');
    assert.equal(ageSince('not a time'), null);
});
