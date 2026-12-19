// Fixture data shared by the console tests.

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
export const fixture = (name) => JSON.parse(fs.readFileSync(path.join(here, 'fixtures', name), 'utf8'));

export function event(seq, taskId, type = 'task.running', extra = {}) {
    return { schemaVersion: 1, seq, eventId: `e-${seq ?? 'x'}-${taskId}-${type}`, ts: '2026-12-17T15:10:00Z', projectId: 'example-0a1b2c3d', taskId, attempt: 1, type, actor: 'factory', data: {}, ...extra };
}