import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';

const [modulePath, cwd, phase] = process.argv.slice(2);
const { loadBaselineInstructions } = await import(pathToFileURL(modulePath));
const { text: baseline, omitted, truncated } = await loadBaselineInstructions({ cwd, maxBytes: 65536 });
assert.deepEqual(omitted, []);
assert.deepEqual(truncated, []);
assert.match(baseline, /AGENTS\.md/u);
assert.match(baseline, /existing global rules/u);
if (phase === 'installed') assert.match(baseline, /正文。/u);
else assert.doesNotMatch(baseline, /正文。/u);
console.log(`Installed DSH rendered global instructions (${phase}).`);
