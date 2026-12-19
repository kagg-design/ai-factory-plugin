// After `vite build`: write the notices of the bundled packages and check that the
// shipped files can pass the public mirror's text policy. Run by `npm run build`.

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const consoleRoot = path.resolve(here, '..');
const dist = path.join(consoleRoot, 'dist');
const BUNDLED = ['react', 'react-dom', 'scheduler', 'tailwindcss', '@tailwindcss/forms'];

// The minifier drops license comments, so the notices ship beside the bundle.
const notices = ['# Third-party notices', '', 'The console bundle in `assets/` includes code from these packages.', ''];
for (const name of BUNDLED) {
    const root = path.join(consoleRoot, 'node_modules', name);
    const manifest = JSON.parse(fs.readFileSync(path.join(root, 'package.json'), 'utf8'));
    const licenseFile = fs.readdirSync(root).find((file) => /^licen[cs]e/i.test(file));
    if (!licenseFile) throw new Error(`No license file in ${name}.`);
    const text = fs.readFileSync(path.join(root, licenseFile), 'utf8').replace(/\r\n/g, '\n').trim();
    notices.push(`## ${name} ${manifest.version} (${manifest.license})`, '', '```text', text, '```', '');
}
fs.writeFileSync(path.join(dist, 'LICENSES.md'), notices.join('\n'));

function files(directory) {
    return fs.readdirSync(directory, { withFileTypes: true }).flatMap((entry) => {
        const full = path.join(directory, entry.name);
        return entry.isDirectory() ? files(full) : [full];
    });
}

const denylist = path.join(consoleRoot, '..', 'maintenance', 'publish-denylist.txt');
const rules = fs.existsSync(denylist)
    ? fs.readFileSync(denylist, 'utf8').replace(/^\uFEFF/, '').split(/\r?\n/)
        .map((line, index) => ({ line: index + 1, text: line.trim() }))
        .filter((rule) => rule.text && !rule.text.startsWith('#'))
        .flatMap((rule) => {
            try { return [{ ...rule, pattern: new RegExp(rule.text, 'i') }]; } catch { process.stderr.write(`deny-list line ${rule.line} is not a JavaScript pattern; checked by the mirror only.\n`); return []; }
        })
    : [];
const hosts = new Set(['www.w3.org', 'reactjs.org', '127.0.0.1', 'localhost']);
const problems = [];
for (const file of files(dist)) {
    const relative = path.relative(consoleRoot, file).replaceAll('\\', '/');
    const text = fs.readFileSync(file, 'utf8');
    if (/[^\x09\x0a\x0d\x20-\x7e]/.test(text)) problems.push(`${relative}: non-ASCII or control character`);
    for (const [, host] of text.matchAll(/\bhttps?:\/\/([\w.-]+)/gi)) if (!hosts.has(host.toLowerCase())) problems.push(`${relative}: URL host ${host}`);
    for (const rule of rules) {
        const hit = rule.pattern.exec(text);
        if (hit) problems.push(`${relative}: deny-list line ${rule.line} matches '${hit[0]}'`);
    }
}
// The lock file ships too: only registry URLs, no funding links (`npm run lock`).
const lockText = fs.readFileSync(path.join(consoleRoot, 'package-lock.json'), 'utf8');
for (const [, host] of lockText.matchAll(/\bhttps?:\/\/([\w.-]+)/gi)) {
    if (host.toLowerCase() !== 'registry.npmjs.org') { problems.push(`package-lock.json: URL host ${host}; run npm run lock`); break; }
}
if (problems.length) {
    process.stderr.write(`The built console cannot be published:\n${problems.join('\n')}\n`);
    process.exit(1);
}
process.stdout.write(`Console build checked: ${files(dist).length} files, ${rules.length} deny-list rules.\n`);
