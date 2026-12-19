#!/bin/bash
# Exercise the daemon's draft guard with recorded pane lines and stubbed tmux.
set -euo pipefail
cd "$(dirname "$0")/.."
{
  sed -n '/^const IDLE_S = /,/^\/\/ Mail that waited/{ /^\/\/ Mail that waited/!p; }' textto.sh
  cat <<'JS'
import assert from 'node:assert/strict'
const hint = 'Auto mode: edits & safe commands auto-approved (shift+tab to cycle)'
const prompt = '\x1b[94m>\x1b[39m '
const gray = s => '\x1b[90m' + s + '\x1b[39m'
const captured = prompt + gray(hint)
const agy = { prog: 'agy', pane: '%1' }
let line = captured, activity = '', cursor = '2'
async function run(cmd, args) {
  if (args[0] === 'capture-pane') return { stdout: '> earlier\n' + line + '\n' }
  if (args[0] === 'list-clients') return { stdout: activity }
  if (args.at(-1) === '#{session_name}') return { stdout: 'test' }
  if (args.at(-1) === '#{cursor_x}' && cursor !== null) return { stdout: cursor + '\n' }
  throw new Error(args.join(' '))
}
assert.equal(await userBusy(agy), null)
assert.deepEqual((await inputLine(agy)).texts, ['earlier', ''])
assert.equal((await inputLine(agy)).screen[1], '> ' + hint)
activity = String(Date.now() / 1000)
assert.match(await userBusy(agy), /typing/)
activity = ''
for (cursor of ['8', null]) assert.match(await userBusy(agy), /draft/)
cursor = '2'
for (line of ['> ' + hint, prompt + hint, prompt + gray('my draft'), captured + '!', prompt + 'x' + gray(hint)]) {
  assert.match(await userBusy(agy), /draft/, line)
}
for (const [prog, mark] of [['codex', '›'], ['claude', '❯']]) {
  line = mark + ' ' + gray(hint)
  assert.equal((await inputLine({ prog })).text, hint)
  line = mark + ' \x1b[2msuggestion\x1b[22m'
  assert.equal((await inputLine({ prog })).text, '')
}
console.log('PASS')
JS
} | node --input-type=module
