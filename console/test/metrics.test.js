import assert from 'node:assert/strict';
import path from 'node:path';
import test from 'node:test';
import { fakeSources, fixture, getJson, rawRequest, startConsole } from './helpers.js';

const EXAMPLE_DATA = path.join('C:\\FactoryRuntime', 'projects', 'example-0a1b2c3d');
const metricsCalls = (sources) => sources.calls.filter(([name]) => name === 'metrics').map(([, args]) => args);

async function withConsole(options, body) {
    const consoleApp = await startConsole(options);
    try { await body(consoleApp); } finally { await consoleApp.close(); }
}

test('machine metrics read every factory of the status document through the bridge', () => withConsole({}, async ({ url, sources }) => {
    const { status, body } = await getJson(url('/api/metrics'));
    assert.equal(status, 200);
    assert.equal(body.scope, 'all');
    assert.equal(body.error, null);
    assert.equal(body.status.error, null);
    assert.deepEqual(body.report.factories.map((factory) => factory.projectId), ['example-0a1b2c3d', 'quiet-11223344', 'broken-0badf00d'], 'an old factory record is not measured');
    assert.deepEqual(body.report.factories.map((factory) => factory.title), ['ExampleShop', 'quiet', 'broken'], 'each factory is named by its status title');
    assert.deepEqual(body.report.factories.map((factory) => factory.name), ['example', 'quiet', 'broken'], 'with the folder name to show beside it');
    const [args] = metricsCalls(sources);
    assert.equal(args.weeks, 26, 'the bridge computes the most weeks once');
    assert.equal(body.report.weeks, 8);
    assert.match(args.now, /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/);
    const { ledgerAt, ...request } = args.projects[0];
    assert.deepEqual(request, { projectId: 'example-0a1b2c3d', name: 'example', projectData: EXAMPLE_DATA, ledgerStatuses: { 'T-42': 'awaiting-review', 'T-43': 'running' } });
    assert.ok(Date.parse(ledgerAt) <= Date.parse(body.status.fetchedAt), 'the replay is checked against the time the status read began');
    assert.deepEqual(args.projects[2].error, { kind: 'factory-unreadable', message: 'state.json is missing.' }, 'an unreadable factory becomes a gap, not zeros');
    assert.equal(args.projects[2].projectData, undefined);
    await getJson(url('/api/metrics'));
    assert.equal(metricsCalls(sources).length, 1, 'an unchanged log is read once');
}));

test('one factory, a weeks choice and an unknown factory', () => withConsole({}, async ({ url, sources }) => {
    const { status, body } = await getJson(url('/api/factories/example-0a1b2c3d/metrics?weeks=12'));
    assert.equal(status, 200);
    assert.equal(body.scope, 'factory');
    assert.equal(body.projectId, 'example-0a1b2c3d');
    const [args] = metricsCalls(sources);
    assert.equal(args.weeks, 26);
    assert.equal(body.report.weeks, 12);
    assert.deepEqual(args.projects.map((project) => project.projectId), ['example-0a1b2c3d']);
    const unknown = await getJson(url('/api/factories/nope-00000000/metrics'));
    assert.equal(unknown.status, 404);
    assert.match(unknown.body.error.message, /'nope-00000000' is not in the status document/);
    assert.equal(metricsCalls(sources).length, 1, 'nothing is read for an unknown factory');
    const old = await getJson(url('/api/factories/old-55667788/metrics'));
    assert.equal(old.status, 404);
    assert.match(old.body.error.message, /old factory record without a repository/);
    assert.equal(metricsCalls(sources).length, 1, 'nothing is read for an old factory record');
}));

test('weeks and factory IDs are validated before any read', () => withConsole({}, async ({ url, sources }) => {
    for (const weeks of ['0', '27', 'x', '2.5', '-1', '', '1e1']) {
        for (const target of ['/api/metrics', '/api/factories/example-0a1b2c3d/metrics']) {
            const { status, body } = await getJson(url(`${target}?weeks=${encodeURIComponent(weeks)}`));
            assert.equal(status, 400, `${target} weeks=${weeks}`);
            assert.equal(body.error.kind, 'weeks');
        }
    }
    for (const projectId of ['-Command:help', '.hidden', 'a b', 'a:b', 'a\\b', 'x'.repeat(201)]) {
        const { status, body } = await getJson(url(`/api/factories/${encodeURIComponent(projectId)}/metrics`));
        assert.equal(status, 400, projectId);
        assert.equal(body.error.kind, 'project-id');
    }
    assert.equal((await getJson(url('/api/metrics?weeks=26'))).status, 200);
    assert.equal((await getJson(url('/api/metrics?weeks=1'))).status, 200);
    assert.deepEqual(metricsCalls(sources).map((args) => args.weeks), [26], 'a weeks change is sliced from the same read');
}));

test('a smaller weeks choice gets the last weeks of the 26 computed once', async () => {
    const weeks = Array.from({ length: 26 }, (_, index) => ({ start: `w${index}`, gaps: index === 25 ? ['g1'] : [], measures: { tasksDone: index } }));
    const metrics = { schemaVersion: 1, weeks: 26, factories: [{ projectId: 'example-0a1b2c3d', gaps: [{ id: 'g1' }, { id: 'g2' }], weeks }], total: { factories: 1, gaps: [{ id: 'example-0a1b2c3d/g1' }], weeks } };
    await withConsole({ sources: fakeSources({ metrics }) }, async ({ url, sources }) => {
        for (const count of [4, 8, 1, 26]) {
            const { report } = (await getJson(url(`/api/metrics?weeks=${count}`))).body;
            assert.equal(report.weeks, count);
            assert.deepEqual(report.factories[0].weeks.map((week) => week.start), weeks.slice(-count).map((week) => week.start), `weeks=${count}`);
            assert.equal(report.total.weeks.length, count);
            assert.equal(report.factories[0].weeks.at(-1).measures.tasksDone, 25, 'the current week is last');
            assert.equal(report.factories[0].gaps.length, 2, 'gap lists are never cut');
        }
        const one = (await getJson(url('/api/factories/example-0a1b2c3d/metrics?weeks=4'))).body.report;
        assert.equal(one.factories[0].weeks.length, 4);
        assert.deepEqual(metricsCalls(sources).map((args) => [args.weeks, args.projects.length]), [[26, 3], [26, 1]], 'one read for all factories and one for the drill-down');
    });
});

test('the metrics endpoints are GET-only behind the identity checks', () => withConsole({}, async (consoleApp) => {
    for (const target of ['/api/metrics', '/api/factories/example-0a1b2c3d/metrics']) {
        for (const method of ['POST', 'PUT', 'DELETE', 'PATCH']) {
            assert.equal((await rawRequest(consoleApp.port, { path: target, method })).status, 405, `${method} ${target}`);
        }
        assert.equal((await rawRequest(consoleApp.port, { path: target, headers: { 'Sec-Fetch-Site': 'cross-site' } })).status, 403, 'cross-site');
        assert.equal((await rawRequest(consoleApp.port, { path: target, headers: { Origin: 'http://example.invalid' } })).status, 403, 'foreign origin');
        assert.equal((await rawRequest(consoleApp.port, { path: target, headers: { Host: 'example.invalid' } })).status, 403, 'foreign host');
        assert.equal((await rawRequest(consoleApp.port, { path: target, headers: { 'X-Forwarded-For': '10.0.0.1' } })).status, 403, 'proxied');
    }
    assert.equal(metricsCalls(consoleApp.sources).length, 0, 'a refused request reads nothing');
}));

test('a failed metrics read is shown and retried, and a log change reads again', async () => {
    const sources = fakeSources({ metrics: new Error('Read-FactoryEvents failed: access denied') });
    await withConsole({ sources }, async ({ url, readModel }) => {
        const failed = (await getJson(url('/api/metrics'))).body;
        assert.equal(failed.report, null);
        assert.equal(failed.error.kind, 'metrics-read');
        assert.match(failed.error.message, /access denied/);
        sources.state.metrics = null;
        assert.notEqual((await getJson(url('/api/metrics'))).body.report, null, 'a failure is not cached');
        await getJson(url('/api/metrics'));
        assert.equal(metricsCalls(sources).length, 2);
        const project = (await readModel.getStatus()).document.projects[0];
        await readModel.readProjectEvents(project);
        await getJson(url('/api/metrics'));
        assert.equal(metricsCalls(sources).length, 3, 'new events read the metrics again');
    });
});

test('an unknown status schema shows its error and reads no metrics', async () => {
    const status = { ...fixture('status-v1.json'), schemaVersion: 2 };
    await withConsole({ sources: fakeSources({ status }) }, async ({ url, sources }) => {
        const { status: code, body } = await getJson(url('/api/metrics'));
        assert.equal(code, 200);
        assert.equal(body.status.error.kind, 'status-schema');
        assert.equal(body.report, null);
        assert.equal((await getJson(url('/api/factories/example-0a1b2c3d/metrics'))).status, 404);
        assert.equal(metricsCalls(sources).length, 0);
    });
});
