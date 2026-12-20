import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

// CI runs these tests without console/node_modules, so no test may reach a package.
const here = path.dirname(fileURLToPath(import.meta.url));
// `import ... from '...'` or `export ... from '...'` at the start of a line (its name list may
// span lines, but holds no parentheses), a bare import, or a dynamic import of a string.
const SPECIFIER = /^\s*(?:import|export)\b[^;'"()]*?\bfrom\s*['"]([^'"]+)['"]|^\s*import\s*['"]([^'"]+)['"]|\bimport\(\s*['"]([^'"]+)['"]/gm;

test('the tests import only node: modules and relative files', () => {
    const queue = fs.readdirSync(here).filter((name) => name.endsWith('.test.js')).map((name) => path.join(here, name));
    const seen = new Set();
    const packages = [];
    while (queue.length) {
        const file = queue.pop();
        if (seen.has(file)) continue;
        seen.add(file);
        for (const [, named, bare, dynamic] of fs.readFileSync(file, 'utf8').matchAll(SPECIFIER)) {
            const specifier = named ?? bare ?? dynamic;
            if (specifier.startsWith('.')) queue.push(path.resolve(path.dirname(file), specifier));
            else if (!specifier.startsWith('node:')) packages.push(`${path.relative(here, file)}: ${specifier}`);
        }
    }
    assert.ok(seen.size > 10, 'the walk reached the tests and the modules they import');
    assert.deepEqual(packages, []);
});
