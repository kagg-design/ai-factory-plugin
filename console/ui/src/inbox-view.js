// What the screens take from /api/inbox, which the page reads once for all of
// them (useInbox in live.js): the header badge, the inbox list and the task
// links of the factory screen show the same read. Plain functions without
// React, so the Node tests use them too.

// The GO and MY CALL tasks and the operator items of a status push, as one
// string: the inbox is read again when they change, not on every push.
export function inboxKey(status) {
    return (status?.document?.projects ?? []).flatMap((project) => [
        ...(project?.tasks ?? []).filter((task) => task?.waitingOn === 'go' || task?.waitingOn === 'my-call')
            .map((task) => `${project.projectId}/${task.taskId}@${task.stage}@${task.updatedAt}`),
        ...(project?.operatorItems ?? []).map((item) => `${project.projectId}/${item?.taskId ?? ''}:${item?.type}@${item?.since ?? ''}`),
    ]).join('|');
}

// How many entries the inbox lists, as its own counts say; null before the first read.
export const inboxWaiting = (inbox) => (Number.isInteger(inbox?.counts?.waiting) ? inbox.counts.waiting : null);

// One task's part of the inbox, for its links on the factory screen: its open
// question records and questions, and whether it has a decision or other items.
export function taskInbox(inbox, projectId, taskId) {
    const group = (inbox?.groups ?? []).find((entry) => entry?.projectId === projectId && entry.taskId === taskId) ?? null;
    return {
        records: group?.records?.length ?? 0,
        questions: (group?.records ?? []).reduce((sum, record) => sum + (record?.questions?.length ?? 0), 0),
        decision: Boolean(group?.decision),
        other: group?.attention?.length ?? 0,
    };
}
