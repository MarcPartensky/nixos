// Builds the droplify front into ONE self-contained HTML file: no external
// font, no CDN, no separate asset. The Python service serves that file as is,
// so it works offline and needs no node at deploy time.
import { build } from 'esbuild';
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));

const bundle = await build({
  entryPoints: [join(here, 'src/app.jsx')],
  bundle: true,
  minify: true,
  format: 'iife',
  target: ['es2020'],
  jsx: 'automatic',
  loader: { '.jsx': 'jsx' },
  define: { 'process.env.NODE_ENV': '"production"' },
  write: false,
  legalComments: 'none',
});

const js = bundle.outputFiles[0].text;
const css = readFileSync(join(here, 'src/styles.css'), 'utf8');
const shell = readFileSync(join(here, 'src/index.html'), 'utf8');

// split/join, not replace(): a replacement string would interpret "$&" in the bundle.
const html = shell.split('/*__CSS__*/').join(css).split('/*__JS__*/').join(js);

const out = join(here, 'dist');
mkdirSync(out, { recursive: true });
writeFileSync(join(out, 'index.html'), html);

console.log(`dist/index.html  ${(html.length / 1024).toFixed(1)} KiB  (js ${(js.length / 1024).toFixed(1)} KiB)`);
