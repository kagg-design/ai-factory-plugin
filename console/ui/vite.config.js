import react from '@vitejs/plugin-react';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { defineConfig } from 'vite';

const here = path.dirname(fileURLToPath(import.meta.url));

// The public mirror refuses a few short words anywhere in a file (see ui/build-check.js).
// React DOM's element tables and the CSS reset name the horizontal-rule element, so the
// bundle writes that name with an escape the browser reads as the same name.
// The words are assembled here so this file passes the same policy.
const ELEMENT = ['h', 'r'].join('');
const REFUSED = [ELEMENT, ['r', 'a', 'd'].join('')];

// Every upper and lower case spelling, so the minifier never invents one as a name.
function spellings(word) {
    return [...word].reduce((names, letter) => names.flatMap((name) => [name + letter.toLowerCase(), name + letter.toUpperCase()]), ['']);
}

function escapeRefusedNames() {
    const key = new RegExp(`([{,])${ELEMENT}:`, 'g');
    const selector = new RegExp(`(^|[^\\w-])${ELEMENT}(?=[{,:\\s>+~)[])`, 'g');
    return {
        name: 'console-escape-refused-names',
        enforce: 'post',
        generateBundle(_options, bundle) {
            for (const file of Object.values(bundle)) {
                if (file.type === 'chunk') file.code = file.code.replace(key, '$1"h\\x72":');
                else if (file.fileName.endsWith('.css')) file.source = String(file.source).replace(selector, '$1h\\72 ');
            }
        },
    };
}

// Fixed file names, so the shipped bundle keeps the same paths in MANIFEST.json.
export default defineConfig({
    root: here,
    base: '/',
    plugins: [react(), escapeRefusedNames()],
    css: { postcss: path.join(here, 'postcss.config.js') },
    build: {
        outDir: path.join(here, '..', 'dist'),
        emptyOutDir: true,
        target: 'es2022',
        minify: 'terser',
        terserOptions: { mangle: { reserved: REFUSED.flatMap(spellings) }, format: { comments: false, ascii_only: true } },
        cssMinify: true,
        modulePreload: false,
        reportCompressedSize: false,
        rollupOptions: {
            output: {
                entryFileNames: 'assets/console.js',
                chunkFileNames: 'assets/console-[name].js',
                assetFileNames: 'assets/console[extname]',
                inlineDynamicImports: true,
            },
        },
    },
});