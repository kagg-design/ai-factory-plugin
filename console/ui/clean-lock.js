// `npm run lock`: npm records each package's funding links in package-lock.json. The
// public mirror reviews every URL host in a file, so the lock keeps only what an install
// needs: versions, registry URLs and integrity hashes.

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const file = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'package-lock.json');
const lock = JSON.parse(fs.readFileSync(file, 'utf8'));
let removed = 0;
for (const entry of Object.values(lock.packages ?? {})) {
    if (entry && 'funding' in entry) { delete entry.funding; removed++; }
}
fs.writeFileSync(file, `${JSON.stringify(lock, null, 2)}\n`);
process.stdout.write(`package-lock.json: removed ${removed} funding entries.\n`);
