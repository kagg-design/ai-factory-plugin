// End-to-end answer through the console with the real factory CLI, run by
// tests/console-inbox.tests.ps1 over its fixture factory:
//   node inbox-e2e.js PLUGIN_ROOT PROJECT_ID RECORD_ID
// Prints one JSON summary line; exits 1 on the first failed check. It sends
// the requests the paired page would send with Node's fetch: no browser runs,
// so the interface itself is not exercised here.

import net from 'node:net';
import { createConsoleApp } from '../server/app.js';
import { ReadModel } from '../server/read-model.js';
import { createCliSources } from '../server/sources.js';
import { SseHub } from '../server/sse.js';

const [pluginRoot, projectId, recordId] = process.argv.slice(2);
const NOTE = '-Repository:C:\\elsewhere "quoted" & done';
const OTHER = '300 seconds; -Yes';

function check(condition, message, detail) {
    if (!condition) {
        process.stdout.write(`${JSON.stringify({ ok: false, message, detail })}\n`);
        process.exit(1);
    }
}

const port = await new Promise((resolve) => {
    const probe = net.createServer().listen({ host: '127.0.0.1', port: 0 }, () => { const { port: free } = probe.address(); probe.close(() => resolve(free)); });
});
const sources = createCliSources({ pluginRoot, pwsh: process.env.CLAUDE_FACTORY_CONSOLE_PWSH || 'pwsh' });
const readModel = new ReadModel({ sources });
const app = createConsoleApp({ port, readModel, hub: new SseHub({ instanceId: 'e2e' }), token: 'shutdown', instanceId: 'e2e' });
await app.listen();
const url = (path) => `http://127.0.0.1:${port}${path}`;
const json = async (path, init) => { const response = await fetch(url(path), init); return { status: response.status, body: await response.json() }; };

try {
    const inbox = await json('/api/inbox');
    const group = inbox.body.groups?.find((entry) => entry.projectId === projectId && entry.records.some((record) => record.id === recordId));
    check(inbox.status === 200 && group, 'the fixture record is in the inbox', inbox.body);
    const record = group.records.find((item) => item.id === recordId);
    check(record.questions.length === 2 && record.answerable === true && record.questions[0].proposedAnswer === 'Yes', 'the record shows its questions and proposals', record);
    // What `factory console pair` and the pairing page do, with the page's own headers.
    const page = { Origin: `http://127.0.0.1:${port}`, 'Sec-Fetch-Site': 'same-origin', 'Content-Type': 'application/json' };
    const { body: issued } = await json('/api/console/pairing', { method: 'POST', headers: { 'X-Console-Token': 'shutdown' } });
    const pairResponse = await fetch(url('/api/console/pair'), { method: 'POST', headers: page, body: JSON.stringify({ code: issued.code }) });
    const paired = await pairResponse.json();
    check(pairResponse.status === 200 && paired.writeToken, 'the page pairs with a one-time code', paired);
    const cookie = pairResponse.headers.getSetCookie()[0].split(';')[0];
    const answer = (body, token = paired.writeToken, headers = { ...page, Cookie: cookie }) => json(`/api/factories/${projectId}/questions/${recordId}/answer`, {
        method: 'POST', headers: { ...headers, 'X-Console-Write-Token': token }, body: JSON.stringify(body) });
    const body = { answers: [{ number: 1, choice: 'yes' }, { number: 2, choice: 'other', text: OTHER }], note: NOTE, expectedVersion: record.version };
    check((await answer(body, 'wrong')).status === 403, 'a wrong token is refused before the CLI runs');
    check((await answer(body, paired.writeToken, { 'Content-Type': 'application/json', Cookie: cookie })).status === 403, 'a client without the page Origin is refused');
    const answered = await answer(body);
    check(answered.status === 200 && answered.body.result?.status === 'answered' && answered.body.record?.status === 'answered', 'the answer closes the record', answered.body);
    check(answered.body.record.answer?.actor === 'operator' && answered.body.record.answer?.note === NOTE, 'the operator note arrives verbatim', answered.body.record.answer);
    const again = await answer(body);
    check(again.status === 409 && again.body.error?.kind === 'record-closed', 'a closed record is refused', again.body);
    const after = await json('/api/inbox');
    check(!after.body.groups.some((entry) => entry.records.some((item) => item.id === recordId)), 'the answered record left the inbox', after.body);
    process.stdout.write(`${JSON.stringify({ ok: true, taskStatus: answered.body.result.taskStatus, answerHash: answered.body.result.answerHash })}\n`);
} finally {
    await readModel.close();
    sources.close();
    await app.close();
}
