// Fixture data shared by the console tests.

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
export const fixture = (name) => JSON.parse(fs.readFileSync(path.join(here, 'fixtures', name), 'utf8'));

export function event(seq, taskId, type = 'task.running', extra = {}) {
    return { schemaVersion: 1, seq, eventId: `e-${seq ?? 'x'}-${taskId}-${type}`, ts: '2026-12-17T15:10:00Z', projectId: 'example-0a1b2c3d', taskId, attempt: 1, type, actor: 'factory', data: {}, ...extra };
}
// A `factory sessions` reader over a message list: the problems fixture's
// sessions, paged the way the CLI pages them.
export function pagedConversation(messages, base = fixture('sessions-problems.json')) {
    return ({ offset = 0, limit = 100 } = {}) => {
        const page = messages.slice(offset, offset + limit);
        const next = offset + page.length;
        return {
            ...structuredClone(base), messages: structuredClone(page),
            paging: { offset, limit, returned: page.length, total: messages.length, nextOffset: next < messages.length ? next : null },
        };
    };
}
