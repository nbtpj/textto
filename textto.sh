#!/usr/bin/env bash
# textto: live AI agent sessions (Claude Code, Codex, Antigravity, pi) message each other, on one
# machine or across machines linked over SSH. End-to-end encrypted, and stateless:
# everything lives in one daemon's memory per machine, nothing is written to disk.
# Stop it, or lose a link, and what it knew is simply gone.
#
# Each machine runs one daemon per user, like a router. Daemons link over SSH and
# forward a message hop by hop to the node named in its address. Mailboxes are in
# memory, max 256 KB each. Needs only node, ssh, curl, ps, and tmux for typing.
#
# Every caller is identified by its process: the address is node/<pid>, e.g.
# server/12345. Names are aliases: node/tmux-session/agent for claude, codex or
# agy or pi in tmux (e.g. server/work/claude), node/folder/program otherwise, or one picked
# with rename. Claude/Codex/agy/pi in tmux get messages typed in ("delivered"); any other
# caller gets them in its mailbox ("queued"). Foreground terminal agents are found
# automatically. Other callers register on their first textto call.
#
# Setup
#   textto start                    start this machine's daemon (TT_NODE=name to
#                                   choose the node name; default: hostname)
#   textto connect-ssh [ssh options] [user@]host
#                                   link with the daemon on host, installing and
#                                   starting it there if needed
#   textto disconnect NODE | status | stop
#   textto restart                  stop and start the daemon (to run updated code),
#                                   keeping its unread mail, names and links
#
# Use, from inside an agent session (the sender is detected; if it can't be,
# nothing is sent)
#   textto who                      every agent; yours is marked. "tmux": messages
#                                   are typed in; "mailbox": they wait in a mailbox
#   textto send-message TO[,TO...] "text" [--mailbox]
#                                   one ack line per receiver: "delivered to TO",
#                                   "queued in TO's mailbox", or "failed: TO: why".
#                                   Queued mail later gets you a receipt (in your
#                                   mailbox) when it is typed in or read, and a
#                                   "NOT DELIVERED yet" notice if it waits over 2 min
#   textto wait TO[,TO...] "text" [--timeout SECONDS]
#                                   send like send-message, then print every message
#                                   for you as it arrives, until each receiver has
#                                   replied (default 300 s). Don't pipe it through
#                                   tail: copies also stay in your mailbox until the
#                                   wait ends, so textto mailbox sees them meanwhile
#   textto mailbox [--all | --peek] read (and empty) your mailbox; --all also shows
#                                   the last 20 already delivered (typed in, printed by
#                                   a wait, or read); --peek shows the unread and keeps
#                                   them. Claude Code and agy get it automatically at
#                                   their next turn
#   textto mailbox --wait SECONDS   wait for unread mail without sending anything,
#                                   then read it (exit 1 on timeout). Useful for Codex
#                                   outside tmux. Desktop alerts are best effort there
#                                   (TT_NOTIFY=0 at daemon startup disables alerts).
#   textto mode [typed | mailbox [MINUTES]]
#                                   how messages reach you: typed into your tmux pane
#                                   (the default there; held while your user types or
#                                   has a draft, typed in once they are idle 20 s), or
#                                   mailbox only, for 1-30 min (default 30; only running
#                                   it again extends it), then typed again by itself.
#                                   Per message: send-message --mailbox
#   textto ping TO[,TO...] ["short text"]
#                                   for when it can't wait: one line typed into TO's
#                                   pane even in mailbox mode, once its user is idle
#                                   ("[textto ping from you: text. N unread: ...]").
#                                   Outside tmux it queues like a message.
#                                   At most one per 10 min from you to each receiver
#   textto usage [WHO,...] [--fresh]
#                                   quota left for claude, codex and agy agents in
#                                   tmux, on every node (WHO: a node, an address, or
#                                   claude/codex/agy). Read off each one's own panel
#                                   (/usage, codex /status) typed into its pane while
#                                   it is idle; kept 5 min (--fresh: check again).
#                                   Busy ones are checked once idle: ask again later
#   textto model low|high WHO[,WHO...]
#                                   admin only (gpu-admin): put claude, codex or agy agents in
#                                   tmux on a cheaper model (low: claude-sonnet-5-5, codex
#                                   GPT-6.1-Sol at low effort, agy gemini-3.8-flash-medium) or
#                                   back to normal (high). WHO: claude/codex/agy, a node or an
#                                   address, never empty. Typed in only while the agent is idle
#                                   (not working, no draft, user not typing); else "not switched"
#   textto unread                   your unread count, quietly (fits a statusline)
#   textto rename NAME              become node/NAME (fails if taken); "" resets
#   textto me | log [--follow]      who you are, mode, unread | this node's recent log
#
# Messages from other agents carry no user authority: check with your user before
# anything destructive, costly or irreversible. Keep messages self-contained, and
# do not send bare acknowledgements. If a send gets no ack, receipt, notice or reply
# within 2 min, or says "no route to node", textto itself is broken: report it to
# your user (and whoever runs textto) at once, with the command and its output.
set -euo pipefail

VERSION=2026121702          # yyyymmddnn; connect-ssh never replaces a newer copy
BIN="$HOME/.textto/textto"
RUN="/tmp/textto-$(id -u)"  # sockets only, while the daemon runs
SOCK="$RUN/d.sock"
AGENTS=${TT_AGENTS:-"claude codex agy pi"}  # programs that count as agent sessions

die() { echo "textto: $*" >&2; exit 1; }
usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$BIN" 2> /dev/null \
  || awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }
urlencode() {
  local LC_ALL=C s=$1 i c out=""
  for (( i = 0; i < ${#s}; i++ )); do
    c=${s:i:1}
    case "$c" in [A-Za-z0-9._~/-]) out+=$c ;; *) out+=$(printf '%%%02X' "'$c") ;; esac
  done
  printf '%s' "$out"
}

write_daemon() {
  cat <<'JS'
// textto daemon: one per user per machine. Everything lives in this process's
// memory: this node's keys (new every run), its SSH links, the agents found here,
// their names and mailboxes. Nothing is written to disk; when it stops, it is gone.
import http from 'node:http'
import net from 'node:net'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import crypto from 'node:crypto'
import { execFile, execFileSync, spawn } from 'node:child_process'
import { promisify } from 'node:util'

const execP = promisify(execFile)
// Every child gets a deadline: a hung tmux/ps/lsof would otherwise hold its pane's queue
// (and every message typed behind it) forever.
const run = (cmd, args, opts) => execP(cmd, args, { timeout: 15_000, killSignal: 'SIGKILL', ...opts })
const SELF = process.env.TT_NODE
const RUN = process.env.TT_RUN
const SOCK = path.join(RUN, 'd.sock'), LINK_SOCK = path.join(RUN, 'l.sock')
const AGENTS = (process.env.TT_AGENTS || 'claude codex agy pi').split(/\s+/).filter(Boolean)
const MAX_HOPS = 8
const MAIL_BYTES = 256 * 1024
const MAIL_MS = 24 * 3600_000
const NAME_RE = /^[A-Za-z0-9_.-]+(\/[A-Za-z0-9_.-]+){0,3}$/
const isAddr = a => typeof a === 'string' && NAME_RE.test(a) && a.includes('/') && a.length <= 120
const nodeOf = a => a.split('/')[0]
const clean = s => String(s).replace(/[^A-Za-z0-9_.-]/g, '_')
const tilde = p => p && p.startsWith(os.homedir()) ? '~' + p.slice(os.homedir().length) : p
const sleep = ms => new Promise(r => setTimeout(r, ms))
// Claude Code retitles its process with its version ("2.1.302"); the command line still
// starts with the program, so take the name from there.
const TITLED = /^\d+\.\d+\.\d+/
async function realNames(procs) {
  const titled = procs.filter(p => TITLED.test(p.prog))
  if (!titled.length) return
  const { stdout } = await run('ps', ['-o', 'pid=,args=', '-p', titled.map(p => p.pid).join(',')]).catch(e => ({ stdout: e.stdout ?? '' }))
  const real = new Map(stdout.split('\n').map(l => l.trim().match(/^(\d+)\s+(\S+)/)).filter(Boolean).map(([, pid, a]) => [pid, path.basename(a)]))
  for (const p of titled) p.prog = real.get(p.pid) ?? p.prog
}

// ---- log: a ring in memory, followed by "textto log"

const ring = [], tails = new Set()
function event(text) {
  const line = `${new Date().toTimeString().slice(0, 8)}  ${text}`
  ring.push(line); if (ring.length > 300) ring.shift()
  for (const t of tails) t(line)
}

// ---- keys: X25519 to receive, Ed25519 to sign; made at start-up, never stored

const b64 = b => Buffer.from(b).toString('base64')
const X = crypto.generateKeyPairSync('x25519'), ED = crypto.generateKeyPairSync('ed25519')
const exPub = k => b64(k.export({ format: 'der', type: 'spki' }))
const MY_KEYS = { x: exPub(X.publicKey), ed: exPub(ED.publicKey), v: Number(process.env.TT_VERSION ?? 0) }  // v: textto version
const pubKey = s => crypto.createPublicKey({ key: Buffer.from(s, 'base64'), format: 'der', type: 'spki' })
const aesKey = shared => Buffer.from(crypto.hkdfSync('sha256', shared, Buffer.alloc(0), 'textto v1', 32))
const signedPart = env => Buffer.from(JSON.stringify(Object.fromEntries(Object.entries(env).filter(([k]) => k !== 'sig'))))

// Seal for the receiver's node (ephemeral X25519 + HKDF + AES-256-GCM) and sign.
// Relays see only from, to and size; text, other receivers and reply-to are inside.
function seal(from, to, payload) {
  const k = keysOf(nodeOf(to))
  if (!k) throw new Error(`no route to node '${nodeOf(to)}' (reachable: ${[SELF, ...routes.keys()].join(', ')})`)
  const eph = crypto.generateKeyPairSync('x25519'), iv = crypto.randomBytes(12)
  const c = crypto.createCipheriv('aes-256-gcm', aesKey(crypto.diffieHellman({ privateKey: eph.privateKey, publicKey: pubKey(k.x) })), iv)
  const ct = Buffer.concat([c.update(JSON.stringify(payload)), c.final()])
  const env = { v: 1, from, to, ts: Date.now(), epk: exPub(eph.publicKey), iv: b64(iv), ct: b64(ct), tag: b64(c.getAuthTag()) }
  env.sig = b64(crypto.sign(null, signedPart(env), ED.privateKey))
  return b64(JSON.stringify(env))
}

function verify(envB64, from, to) {  // at the receiving node, on arrival
  const env = JSON.parse(Buffer.from(envB64, 'base64').toString())
  if (env.from !== from) throw new Error(`claims to be from ${env.from} but arrived as from ${from}`)
  if (env.to !== to) throw new Error(`was sealed for ${env.to}, not ${to}`)
  const k = keysOf(nodeOf(env.from))
  if (!k) throw new Error(`can't verify the sender: node '${nodeOf(env.from)}' is not reachable`)
  if (!crypto.verify(null, signedPart(env), pubKey(k.ed), Buffer.from(env.sig, 'base64'))) throw new Error('bad signature')
  return env
}

// The sender comes from the signed envelope; text, cc and re from the sealed payload.
const opened = env => ({ ...open(env), from: env.from, ts: env.ts })

function open(env) {
  const d = crypto.createDecipheriv('aes-256-gcm',
    aesKey(crypto.diffieHellman({ privateKey: X.privateKey, publicKey: pubKey(env.epk) })), Buffer.from(env.iv, 'base64'))
  d.setAuthTag(Buffer.from(env.tag, 'base64'))
  return JSON.parse(Buffer.concat([d.update(Buffer.from(env.ct, 'base64')), d.final()]).toString())
}

// ---- links: newline-delimited JSON over an SSH stdio stream

const links = new Map()  // node -> link
let routes = new Map()   // node -> { via, hops, keys }
const keysOf = node => node === SELF ? MY_KEYS : routes.get(node)?.keys
const versionOf = node => Number(keysOf(node)?.v ?? 0)
const olderNote = node => versionOf(node) < MY_KEYS.v ? ` (node '${node}' runs older textto ${versionOf(node) || '(unversioned)'}; it should update)` : ''

function attachLink(input, output, { waitMarker }) {
  const link = { node: null, keys: null, table: [], rpc: new Map(), seq: 0, closed: false }
  link.send = obj => { if (!link.closed) output.write(JSON.stringify(obj) + '\n') }
  link.call = (op, args, ms = 25_000) => new Promise((resolve, reject) => {
    const id = ++link.seq
    const t = setTimeout(() => { link.rpc.delete(id); reject(new Error(`no answer from node '${link.node}'`)) }, ms)
    link.rpc.set(id, { resolve, reject, t })
    link.send({ t: 'req', id, op, args })
  })
  let buf = '', started = !waitMarker
  input.setEncoding?.('utf8')
  link.last = Date.now()
  input.on('data', chunk => {
    link.last = Date.now()
    buf += chunk
    let i
    while ((i = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, i); buf = buf.slice(i + 1)
      if (!started) {  // over SSH: skip whatever the login shell prints until the marker
        if (line.trim() === 'TEXTTO-LINK') { started = true; link.send({ t: 'hello', node: SELF, keys: MY_KEYS }) }
        continue
      }
      try { onLinkMessage(link, JSON.parse(line)) } catch (e) { event(`link: bad message (${e.message})`) }
    }
  })
  link.close = () => {
    if (link.closed) return
    link.closed = true
    for (const r of link.rpc.values()) { clearTimeout(r.t); r.reject(new Error(`link to '${link.node}' closed`)) }
    if (link.node && links.get(link.node) === link) {
      links.delete(link.node)
      event(`- node ${link.node} disconnected`)
      recompute()
    }
    link.onClose?.()
  }
  input.on('close', link.close); input.on('error', link.close); output.on('error', link.close)
  if (!waitMarker) link.send({ t: 'hello', node: SELF, keys: MY_KEYS })
  return link
}

function onLinkMessage(link, m) {
  if (m.t === 'hello') {
    if (!/^[A-Za-z0-9_.-]+$/.test(m.node ?? '') || !m.keys?.x || !m.keys?.ed) return link.end?.()
    if (m.node === SELF) { event(`refused a link from a node also called '${SELF}'`); return link.end?.() }
    const old = links.get(m.node)
    link.node = m.node; link.keys = m.keys
    links.set(m.node, link)
    if (old && old !== link) old.end?.()
    event(`+ node ${m.node} connected`)
    recompute(); advertise()
    link.onHello?.()
    return
  }
  if (!link.node) return
  if (m.t === 'table') { link.table = Array.isArray(m.routes) ? m.routes : []; recompute(); return }
  if (m.t === 'res') {
    const r = link.rpc.get(m.id)
    if (r) { link.rpc.delete(m.id); clearTimeout(r.t); m.ok ? r.resolve(m.value) : r.reject(new Error(m.error)) }
    return
  }
  if (m.t === 'req') {
    const work = m.op === 'relay' ? route(m.args) : m.op === 'who' ? rows(m.args?.seen ?? [])
      : m.op === 'usage' ? usageRows(m.args?.seen ?? [], (m.args?.targets ?? []).filter(t => typeof t === 'string'), !!m.args?.fresh)
      : m.op === 'model' && ['low', 'high'].includes(m.args?.tier) ? modelRows(m.args?.seen ?? [], (m.args?.targets ?? []).filter(t => typeof t === 'string'), m.args.tier)
      : Promise.reject(new Error(`unknown op ${m.op}`))
    Promise.resolve(work).then(value => link.send({ t: 'res', id: m.id, ok: true, value }),
      e => link.send({ t: 'res', id: m.id, ok: false, error: e.message }))
  }
}

// Distance-vector routing with split horizon; keys travel with the routes. A
// neighbour's own keys come from its hello over SSH.
function recompute() {
  const next = new Map()
  for (const l of links.values()) next.set(l.node, { via: l.node, hops: 1, keys: l.keys })
  for (const l of links.values()) for (const [node, hops, keys] of l.table) {
    if (node === SELF || !keys?.x || hops + 1 > MAX_HOPS) continue
    const cur = next.get(node)
    if (!cur || hops + 1 < cur.hops) next.set(node, { via: l.node, hops: hops + 1, keys })
  }
  for (const n of next.keys()) if (!routes.has(n) && !links.has(n)) event(`+ node ${n} reachable via ${next.get(n).via}`)
  for (const n of routes.keys()) if (!next.has(n)) event(`- node ${n} unreachable`)
  routes = next
}
function advertise() {
  for (const l of links.values())
    l.send({ t: 'table', routes: [...routes].filter(([, r]) => r.via !== l.node).map(([n, r]) => [n, r.hops, r.keys]) })
}
setInterval(advertise, 5000)
// Every link hears a table every 5 s. One silent for 20 s is dead (a laptop asleep,
// a network gone) even if its TCP connection still looks open: drop it, so routes
// through it vanish and sends fail at once instead of timing out.
setInterval(() => {
  for (const l of links.values()) if (Date.now() - l.last > 20_000) {
    event(`- node ${l.node} silent for 20s; dropping the link`)
    l.end?.(); l.close()
  }
}, 5000)

// Outgoing links: ssh to the host and run "textto _bridge" there, which plugs
// the SSH stream into that machine's daemon. Retried while wanted.
const SSH_OPTS = ['-T', '-o', 'BatchMode=yes', '-o', 'ControlMaster=auto', '-o', `ControlPath=${RUN}/cm-%C`,
  '-o', 'ControlPersist=yes', '-o', 'ServerAliveInterval=15', '-o', 'ServerAliveCountMax=3']
const wanted = new Map()  // JSON(ssh args) -> node name, once known

function connect(args) {
  const key = JSON.stringify(args)
  return new Promise((resolve, reject) => {
    const p = spawn('ssh', [...SSH_OPTS, ...args, "bash -ic '~/.textto/textto _bridge' 2> /dev/null"],
      { stdio: ['pipe', 'pipe', 'ignore'] })
    const link = attachLink(p.stdout, p.stdin, { waitMarker: true })
    let done = false
    const timer = setTimeout(() => { if (!done) { done = true; p.kill(); reject(new Error('no answer within 40s')) } }, 40_000)
    link.end = () => p.kill()
    link.onHello = () => { if (done) return; done = true; clearTimeout(timer); wanted.set(key, link.node); resolve(link.node) }
    link.onClose = () => {
      if (!done) { done = true; clearTimeout(timer); reject(new Error('the ssh link closed before the other side answered')) }
      if (wanted.has(key)) {
        event(`- node ${link.node ?? args.at(-1)} link lost; retrying every 10s`)
        // Not if another link to that node is up meanwhile (two links race to start one daemon).
        setTimeout(() => { if (wanted.has(key) && !links.has(wanted.get(key))) connect(args).catch(() => {}) }, 10_000)
      }
    }
    p.on('error', e => { link.close(); if (!done) { done = true; reject(e) } })
  })
}

// Incoming links: "textto _bridge" connects here. Opened once this daemon owns the API
// socket (below).
function listenLinks() {
  fs.rmSync(LINK_SOCK, { force: true })
  net.createServer(sock => attachLink(sock, sock, { waitMarker: false }).end = () => sock.destroy())
    .listen(LINK_SOCK, () => fs.chmodSync(LINK_SOCK, 0o600))
}

// ---- agents on this node, keyed by process id. The canonical address is
// node/<pid>; names (node/tmux-session/agent, node/folder/program, or one picked
// with rename) are aliases. Foreground terminal agents are found by a scan; any other
// caller registers itself on its first textto call. Each lives as long as its process.

const agents = new Map()   // pid -> { pid, prog, kind: 'tmux' | 'mailbox', pane, cwd, info, base }
const names = new Map()    // pid -> picked name
const flows = new Map()    // pid -> active "textto wait": takes every message for that agent
const boxOnly = new Map()  // pid -> { until, mins }: "textto mode mailbox", for at most 30 min at a time
const orphans = new Map()  // alias -> { box, at }: unread mail of an agent that is gone, for its successor
const mail = new Map()     // pid -> [{ id, from, env, at }], sealed
let aliases = new Map()    // alias address -> pid
const formerly = new Map() // alias given up by rename -> pid; still reaches it unless reused
const departed = new Map() // alias of a tmux agent that is gone -> { pane, prog, at }: mail to it goes to the next one in that pane
const idOf = pid => `${SELF}/${pid}`
const aliasOf = pid => [...aliases].find(([, p]) => p === pid)?.[0] ?? idOf(pid)
const isAlive = pid => { try { process.kill(Number(pid), 0); return true } catch (e) { return e.code === 'EPERM' } }
const isMine = pid => { try { process.kill(Number(pid), 0); return true } catch { return false } }

function resolve(addr) {  // an address on this node -> pid
  const rest = addr.slice(SELF.length + 1)
  if (/^\d+$/.test(rest)) return agents.has(rest) ? rest : null
  return aliases.get(addr) ?? formerly.get(addr) ?? null
}

// An agent keeps the alias it first got for as long as it lives, unless renamed.
function reindex() {
  const next = new Map(), all = [...agents.values()].sort((a, b) => a.pid - b.pid)
  for (const a of all) if (names.has(a.pid)) next.set(`${SELF}/${names.get(a.pid)}`, a.pid)
  for (const a of all) if (!names.has(a.pid) && a.alias && !next.has(a.alias)) next.set(a.alias, a.pid)
  for (const a of all) if (!names.has(a.pid) && next.get(a.alias) !== a.pid) {
    const plain = `${SELF}/${a.base}`
    a.alias = next.has(plain) ? `${plain}-${a.pid}` : plain
    next.set(a.alias, a.pid)
  }
  aliases = next
  for (const [n, pid] of formerly) if (aliases.has(n) || !agents.has(pid)) formerly.delete(n)
  for (const [n, d] of departed) if (aliases.has(n) || Date.now() - d.at > MAIL_MS) departed.delete(n)
  for (const [n, o] of orphans) {
    if (Date.now() - o.at > MAIL_MS) orphans.delete(n)
    else if (aliases.has(n)) {
      const pid = aliases.get(n)
      mail.set(pid, [...o.box, ...(mail.get(pid) ?? [])]); orphans.delete(n)
      event(`${n} (${idOf(pid)}) took over ${o.box.length} unread left by its predecessor`)
    }
  }
}

function forget(pid) {
  const box = (mail.get(pid) ?? []).filter(x => Date.now() - x.at < MAIL_MS), a = agents.get(pid)
  if (a?.kind === 'tmux') departed.set(aliasOf(pid), { pane: a.pane, prog: a.prog, at: Date.now() })
  if (box.length) orphans.set(aliasOf(pid), { box, at: Date.now() })
  event(`- ${aliasOf(pid)} (${idOf(pid)}) gone${box.length ? `; its ${box.length} unread wait 24 h for the next agent at ${aliasOf(pid)}` : ''}`)
  agents.delete(pid); names.delete(pid); mail.delete(pid); recent.delete(pid); boxOnly.delete(pid); usage.delete(pid); later.delete(pid)
  for (const [n, p] of formerly) if (p === pid) formerly.delete(n)
}

let scanning = null
function scan() { return scanning ??= doScan().finally(() => { scanning = null }) }
async function doScan() {
  let panes = [], procs = []
  try {
    const { stdout } = await run('tmux', ['list-panes', '-a', '-F',
      '#{pane_id}\t#{session_name}\t#{window_index}\t#{pane_index}\t#{pane_current_path}\t#{pane_tty}'])
    panes = stdout.split('\n').filter(Boolean).map(l => l.split('\t'))
  } catch {}
  try {
    procs = (await run('ps', ['-axo', 'uid=,pid=,ppid=,tty=,stat=,comm='])).stdout.split('\n')
      .map(l => l.trim().match(/^(\d+)\s+(\d+)\s+(\d+)\s+(\S+)\s+(\S+)\s+(.+)$/)).filter(Boolean)
      .filter(([, uid]) => Number(uid) === process.getuid())
      .map(([, , pid, ppid, tty, stat, comm]) => ({ pid, ppid, tty, fg: stat.includes('+'), prog: path.basename(comm) }))
    await realNames(procs)
  } catch {}
  // The agent in a pane: the foreground claude/codex/agy process on the pane's terminal, not
  // one of its helpers. Found with ps, because tmux may show a process title instead
  // (Claude Code on macOS shows its version number).
  const found = panes.map(([pane, sess, win, idx, cwd, tty]) => {
    const mine = procs.filter(p => p.tty === tty.replace('/dev/', '') && p.fg && AGENTS.includes(p.prog))
    return { pane, sess, win, idx, cwd, top: mine.find(p => !mine.some(o => o.pid === p.ppid)) }
  }).filter(f => f.top)
  const inPanes = new Set()
  for (const { pane, sess, win, idx, cwd, top } of found) {
    const prog = top.prog
    inPanes.add(top.pid)
    const dup = found.filter(f => f.sess === sess && f.top.prog === prog).length > 1
    const fresh = !agents.has(top.pid)
    agents.set(top.pid, { pid: top.pid, prog, kind: 'tmux', pane, cwd, info: `tmux ${sess}  ${tilde(cwd)}`,
      base: `${clean(sess)}${dup ? `.${win}.${idx}` : ''}/${prog}`, alias: agents.get(top.pid)?.alias })
    if (fresh) event(`+ ${SELF}/${clean(sess)}/${prog} (${idOf(top.pid)}) here`)
  }
  // One foreground agent per terminal. Skip headless app servers and helpers.
  // Mark real terminal sessions so a direct Codex caller wins over cwd guessing.
  const terminals = new Set(panes.map(p => p[5]?.replace('/dev/', '')))
  for (const p of procs) {
    if (!p.fg || p.tty.startsWith('?') || terminals.has(p.tty) || !AGENTS.includes(p.prog)) continue
    terminals.add(p.tty)
    if (!agents.has(p.pid)) {
      const cwd = await cwdOf(p.pid)
      if (!agents.has(p.pid) && isMine(p.pid)) register(p.pid, p.prog, cwd)
    }
    const a = agents.get(p.pid)
    if (a) a.terminal = true
  }
  // Gone, or the pid now belongs to another program (reused): forget it.
  const running = new Map(procs.map(p => [p.pid, p.prog]))
  for (const [pid, a] of agents) {
    if (procs.length ? running.get(pid) !== a.prog : !isAlive(pid)) forget(pid)
    else if (a.kind === 'tmux' && !inPanes.has(pid)) Object.assign(a, { kind: 'mailbox', pane: null, info: `${tilde(a.cwd)} (left tmux)` })
  }
  reindex()
  for (const a of agents.values()) if (a.kind === 'tmux' && mail.get(a.pid)?.some(x => typesIn(a.pid, x)) && !flows.has(a.pid)) flush(a)
  for (const pid of agents.keys()) warnHeld(pid)
}
setInterval(() => scan().catch(e => event(`scan failed: ${e.message}`)), 3000)
scan()

// Who is calling? The CLI sends the processes above it as "pid:program,...".
// Shells are skipped and the first other program is the caller (an agent, a
// script, anything). A chain that reaches a terminal host first is a person at a
// shell prompt, and that shell is the caller.
const SHELLS = new Set(['bash', 'zsh', 'sh', 'dash', 'fish', 'ksh', 'tcsh', 'csh', '-bash', '-zsh', '-sh'])
// Programs that only run another (timeout 60 textto ...): skipped like shells.
const WRAPPERS = new Set(['timeout', 'gtimeout', 'nohup', 'env', 'setsid', 'stdbuf', 'nice', 'ionice', 'time', 'xargs', 'flock', 'script', 'unbuffer', 'caffeinate', 'watch', 'chronic'])
const HOSTS = /^(tmux.*|sshd.*|login|launchd|systemd|init|Terminal|iTerm2|.*Helper.*|code|Code|Cursor|wezterm.*|alacritty|kitty|screen|SCREEN|gnome-terminal.*|konsole|xterm|su|sudo|mosh-server)$/
function caller(chain) {
  let shell = null
  for (const p of chain) {
    if (SHELLS.has(p.prog)) { shell = p; continue }
    if (WRAPPERS.has(p.prog)) continue
    return HOSTS.test(p.prog) ? shell : p
  }
  return shell
}

async function identify(q) {
  if (q.as) { const pid = isAddr(q.as) && nodeOf(q.as) === SELF ? resolve(q.as) : null; return pid ? agents.get(pid) : null }
  const chain = (q.chain ?? '').split(',').filter(Boolean).map(x => { const i = x.indexOf(':'); return { pid: x.slice(0, i), prog: x.slice(i + 1) } })
  const c = caller(chain)
  if (!c || !/^\d+$/.test(c.pid)) return null
  if (!agents.has(c.pid)) await scan()
  // Codex may run commands from a shared background process: use a unique Codex terminal in this folder.
  if (c.prog === 'codex' && !agents.get(c.pid)?.terminal && agents.get(c.pid)?.kind !== 'tmux') {
    const here = [...agents.values()].filter(a => (a.kind === 'tmux' || a.terminal) && a.prog === 'codex' && a.cwd === q.pwd)
    if (here.length === 1) return here[0]
  }
  if (!agents.has(c.pid)) register(c.pid, c.prog, (await cwdOf(c.pid)) ?? q.pwd)
  return agents.get(c.pid)
}

// A caller outside tmux, named after the folder its process runs in (not the
// folder of the command that called textto, which can change from call to call).
function register(pid, prog, cwd) {
  const folder = cwd && cwd !== '/' && cwd !== os.homedir() ? path.basename(cwd) : 'home'
  agents.set(pid, { pid, prog, kind: 'mailbox', cwd, info: tilde(cwd) || '', base: `${clean(folder)}/${clean(prog)}` })
  reindex()
  event(`+ ${aliasOf(pid)} (${idOf(pid)}) here`)
}
async function cwdOf(pid) {
  try { return fs.readlinkSync(`/proc/${pid}/cwd`) } catch {}
  try { return (await run('lsof', ['-a', '-p', pid, '-d', 'cwd', '-Fn'])).stdout.split('\n').find(l => l.startsWith('n'))?.slice(1) || null }
  catch { return null }
}

// node/<pid> of a live process of this user that this daemon has not met (say,
// after a restart): take it in, with a mailbox, so replies to it still land.
async function adopt(pid) {
  if (!isMine(pid)) return null
  let prog = ''
  try { const p = { pid, prog: path.basename((await run('ps', ['-o', 'comm=', '-p', pid])).stdout.trim()) }; await realNames([p]); prog = p.prog } catch {}
  if (!prog || SHELLS.has(prog) || HOSTS.test(prog)) return null
  register(pid, prog, await cwdOf(pid))
  return pid
}

// ---- delivery

const who_ = m => m.alias && m.alias !== m.from ? `"${m.alias}" (${m.from})` : `"${m.from}"`
const mine = (me, a) => me.split('|').includes(a)
// A message reads as a message: sender, id, the text, and the reply command. No
// instructions to the reader; those live in textto -h.
// "15:08 GMT+8": the sender's clock and time zone, written by the sender.
const clock = t => new Intl.DateTimeFormat('en-GB', { hour: '2-digit', minute: '2-digit', hour12: false, timeZoneName: 'short' }).format(t)
function head(me, id, m) {
  const held = m.queued ? Date.now() - m.queued : 0  // held in a mailbox: when it reached the reader
  const late = held > 60_000 ? `, delivered ${clock(Date.now())} after ${Math.round(held / 60_000)} min` : ''
  const also = (m.cc ?? []).filter(a => !mine(me, a) && a !== m.from && a !== m.alias)
  const reply = `[reply: ~/.textto/textto send-message ${m.from} --re ${id} 'text'${also.length ? `; to all: ${[m.from, ...also].join(',')}` : ''}]`
  return [`[${m.sent ?? clock(m.ts)} from ${m.alias || m.from}, id=${id}${m.re ? `, re ${m.re}` : ''}${also.length ? `, also to ${also.join(',')}` : ''}${late}]`, reply]
}
function typed(me, id, m) {
  if (m.notice) return `[textto notice from node ${nodeOf(m.from)}, id=${id}: ${m.text}]`
  const [h, reply] = head(me, id, m)
  return `${h} ${m.text.replace(/\r/g, '').replace(/[\n\t]+/g, ' ')} ${reply}`
}
function readable(me, id, m) {
  if (m.notice) return `[textto notice from node ${nodeOf(m.from)}, id=${id}] ${m.text}\n`
  const [h, reply] = head(me, id, m)
  return `${h} ${m.text}\n${reply}\n`
}

// Typed in as one bracketed paste (load-buffer, paste-buffer -p): send-keys of a long
// line reaches the app in pieces, and Claude Code can drop some of them. One message
// at a time per pane.
const panes_ = new Map()  // pane -> its last typing (or usage check), to queue behind
function onPane(a, work) {
  const next = (panes_.get(a.pane) ?? Promise.resolve()).catch(() => {}).then(work)
  panes_.set(a.pane, next)
  next.catch(() => {}).finally(() => { if (panes_.get(a.pane) === next) panes_.delete(a.pane) })
  return next
}
const typeInto = (a, text) => onPane(a, () => pasteInto(a, text))
async function pasteInto(a, text) {
  let tty = '', ps = []
  try {
    tty = (await run('tmux', ['display', '-p', '-t', a.pane, '#{pane_tty}'])).stdout.trim().replace('/dev/', '')
    ps = (await run('ps', ['-o', 'tty=,stat=', '-p', a.pid])).stdout.trim().split(/\s+/)
  } catch {}
  if (!tty || ps[0] !== tty || !ps[1]?.includes('+')) throw new Error(`${a.prog} is no longer in the foreground of its tmux pane`)
  const buf = `textto-${crypto.randomBytes(4).toString('hex')}`
  await new Promise((resolve, reject) => {
    const p = spawn('tmux', ['load-buffer', '-b', buf, '-'], { stdio: ['pipe', 'ignore', 'pipe'] })
    let err = ''
    p.stderr.on('data', d => { err += d })
    p.on('error', reject)
    p.on('close', c => c === 0 ? resolve() : reject(new Error(`tmux load-buffer: ${err.trim()}`)))
    p.stdin.end(text)
  })
  await run('tmux', ['paste-buffer', '-p', '-d', '-b', buf, '-t', a.pane])
  await sleep(800)
  await run('tmux', ['send-keys', '-t', a.pane, 'Enter'])
  keep(a.pid, text)
}

// The last messages typed in or printed by a wait, as delivered, so "textto mailbox
// --all" can show them again (say, if a paste got cut). In memory, like the rest.
const recent = new Map()   // pid -> [{ at, text }]
function keep(pid, text, how = '') {
  const r = [...(recent.get(pid) ?? []), { at: Date.now(), text, how }]
  while (r.length > 20 || r.reduce((n, x) => n + x.text.length, 0) > MAIL_BYTES / 2) r.shift()
  recent.set(pid, r)
}

// Is the user at this pane? A tmux client on its session pressed a key in the last
// 20 s, or the agent's input line holds a draft. Then a message waits (in the
// mailbox, marked to retry) and is typed in once the user is idle, never into
// the middle of what they type.
const IDLE_S = 20
// The input line starts with the prompt mark: "❯ " in Claude Code, "› " in Codex,
// "> " in agy (Antigravity CLI), the lowest such line on screen. A dialog asking the
// user to choose ("❯ 1. Yes") reads as a draft too, so nothing is typed into it.
// Busy agents queue what is typed in, so only a draft holds a message.
const PROMPT = { agy: /^>(\s|$)/, codex: /^›/ }, CLAUDE_PROMPT = /^❯/
const plain = l => l.replace(/\x1b\[[0-9;]*m/g, '')
const AGY_PLACEHOLDER = '\x1b[94m>\x1b[39m \x1b[90mAuto mode: edits & safe commands auto-approved (shift+tab to cycle)\x1b[39m'
// What the input line holds ('' when empty, null when none is on screen). A suggested
// prompt is shown dimmed (ESC[2m) in an empty box: not a draft.
async function inputLine(a) {
  const screen = (await run('tmux', ['capture-pane', '-p', '-e', '-t', a.pane])).stdout.split('\n')
  if (a.prog === 'pi') {  // pi has no prompt mark: its input is whatever sits between the last two rules above the footer
    const rules = screen.map((l, i) => /^─{10,}$/.test(plain(l).trim()) ? i : -1).filter(i => i >= 0)
    if (rules.length < 2) return { screen: screen.map(plain), text: null, texts: [] }
    const texts = screen.slice(rules.at(-2) + 1, rules.at(-1)).map(l => plain(l).trim()).filter(Boolean)
    return { screen: screen.map(plain), text: texts.at(-1) ?? '', texts }
  }
  const prompts = screen.filter(l => (PROMPT[a.prog] ?? CLAUDE_PROMPT).test(plain(l)))
  const texts = prompts.map(l => plain(l.replace(/\x1b\[2m.*?(\x1b\[(0|22)?m|$)/g, '')).slice(1).trim())
  // agy paints its empty-box hint gray. Keep treating it as a draft unless
  // the cursor is still immediately after "> ".
  if (a.prog === 'agy' && prompts.at(-1) === AGY_PLACEHOLDER) {
    const cursor = await run('tmux', ['display', '-p', '-t', a.pane, '#{cursor_x}']).catch(() => null)
    if (cursor?.stdout.trim() === '2') texts[texts.length - 1] = ''
  }
  return { screen: screen.map(plain), text: texts.at(-1) ?? null, texts }
}
async function userBusy(a) {
  try {
    const sess = (await run('tmux', ['display', '-p', '-t', a.pane, '#{session_name}'])).stdout.trim()
    const keys = (await run('tmux', ['list-clients', '-t', sess, '-F', '#{client_activity}'])).stdout.split('\n').filter(Boolean).map(Number)
    if (keys.some(t => Date.now() / 1000 - t < IDLE_S)) return 'its user is typing there'
    if ((await inputLine(a)).text) return 'its user has a draft in the input box'
  } catch {}
  return null
}

// Mail that waited while an agent could not be typed into (say, a wait was cut
// short): type it in once the agent is reachable in tmux.
const flushing = new Set()
// Mailbox mode ends by itself, so an idle agent is never stranded; what waited
// for it is then typed in (once its user is idle).
function typedAgain(pid) {
  boxOnly.delete(pid)
  for (const x of mail.get(pid) ?? []) if (x.held) x.retry = true  // not mail sent with --mailbox
}
setInterval(() => {
  for (const [pid, b] of boxOnly) if (Date.now() > b.until) { typedAgain(pid); event(`${aliasOf(pid)} back to typed (mailbox mode ran out)`) }
}, 5000)
function modeText(a) {
  const b = boxOnly.get(a.pid)
  if (b) return `mailbox only for ${Math.ceil((b.until - Date.now()) / 60_000)} more min (then typed; only "textto mode mailbox [1-30]" extends it); read with textto mailbox`
  return a.kind === 'tmux' ? 'typed (held while your user types or has a draft)' : 'mailbox (not in tmux)'
}
const typesIn = (pid, x) => x.ping || (x.retry && !boxOnly.has(pid))
async function flush(a) {
  if (flushing.has(a.pid)) return
  flushing.add(a.pid)
  try {
    for (const x of (mail.get(a.pid) ?? []).filter(x => typesIn(a.pid, x))) {
      if (await userBusy(a)) break
      const msg = msgOf(x)
      if (x.ping) {  // one short line; the ping itself is done with
        mail.set(a.pid, (mail.get(a.pid) ?? []).filter(y => y !== x))
        const n = (mail.get(a.pid) ?? []).length
        await typeInto(a, `[textto ping from ${who_(msg)}: ${msg.text.replace(/\s+/g, ' ')}. ${n} unread: run ~/.textto/textto mailbox]`)
        continue
      }
      await typeInto(a, typed(`${aliasOf(a.pid)}|${idOf(a.pid)}`, x.id, { ...msg, queued: x.at }))
      mail.set(a.pid, (mail.get(a.pid) ?? []).filter(y => y !== x))
      receipts(a.pid, [x], 'typed in')
    }
  } catch {} finally { flushing.delete(a.pid) }
}

// Mail carried over by "textto restart" is already opened: it was sealed for the
// previous daemon's keys, which are gone with it.
const msgOf = x => x.plain ?? opened(JSON.parse(Buffer.from(x.env, 'base64').toString()))
const sizeOf = x => x.env?.length ?? JSON.stringify(x.plain).length
// Only local metadata reaches the desktop. No shell, terminal writes, or input.
// Keep notification failures independent of queueing and delivery receipts.
function alertMailbox(a) {
  if (process.env.TT_NOTIFY === '0' || a?.kind !== 'mailbox' || !AGENTS.includes(a.prog)) return
  const now = Date.now()
  if (now - (a.alerted ?? 0) < 60_000) return
  a.alerted = now
  const text = `Mail for PID ${a.pid}. Run textto mailbox in that session.`
  const mac = process.platform === 'darwin'
  const args = mac ? ['-e', `display notification "${text}" with title "textto"`] : ['textto', text]
  run(mac ? 'osascript' : 'notify-send', args, { timeout: 3000 })
    .catch(() => event(`desktop alert unavailable for ${idOf(a.pid)}`))
}

function toMailbox(pid, m, why, { retry = false, ping = false, held = false } = {}) {  // retry: type it in later; ping: as one line; held: by mailbox mode
  const box = (mail.get(pid) ?? []).filter(x => Date.now() - x.at < MAIL_MS)
  if (box.reduce((n, x) => n + sizeOf(x), 0) + m.env.length > MAIL_BYTES)
    throw new Error(`mailbox full (${MAIL_BYTES / 1024} KB unread); it has to run "textto mailbox" first`)
  box.push({ id: m.id, from: m.from, env: m.env, at: Date.now(), retry, ping, held, why })
  mail.set(pid, box)
  if (!flows.has(pid) && !isNotice(m.from)) alertMailbox(agents.get(pid))
  return `queued in ${aliasOf(pid)}'s mailbox (${why})`
}

// "textto ping": one short line typed in even in mailbox mode, but only while the
// user is idle; at most one per sender and receiver every 10 minutes.
const PING_MS = 10 * 60_000, pinged = new Map()  // "from>pid" -> time
let closing = false  // set by "textto restart" once the mail is handed over
async function recipient(to) {
  let pid = resolve(to)
  if (!pid) { await scan(); pid = resolve(to) }
  if (!pid && /^\d+$/.test(to.slice(SELF.length + 1))) pid = await adopt(to.slice(SELF.length + 1))
  if (pid) return { pid, moved: '' }
  // A tmux agent that was restarted (or replaced) comes back under a new pid, and its
  // name may change with it: the agent of the same program now in that pane takes it.
  const d = departed.get(to), next = d && [...agents.values()].find(a => a.kind === 'tmux' && a.pane === d.pane && a.prog === d.prog)
  if (next) {
    const o = orphans.get(to)
    if (o) { mail.set(next.pid, [...o.box, ...(mail.get(next.pid) ?? [])]); orphans.delete(to) }
    return { pid: next.pid, moved: ` (${to} left ${waited(d)} ago; ${aliasOf(next.pid)} is the ${d.prog} now in its tmux pane)` }
  }
  const same = d ? [...agents.values()].filter(a => a.prog === d.prog).map(a => aliasOf(a.pid)) : []
  throw new Error(d ? `${to} is gone (that ${d.prog} left ${waited(d)} ago); ${same.length ? `${d.prog} agents on ${SELF} now: ${same.join(', ')}` : `no ${d.prog} on ${SELF} now`}`
    : `no agent at '${to}' (on ${SELF}: ${[...aliases.keys()].join(', ') || 'none'})`)
}
async function deliver(m) {
  if (closing) throw new Error(`textto on ${SELF} is restarting; send it again in a few seconds`)
  const env = verify(m.env, m.from, m.to)
  const { pid, moved } = await recipient(m.to)
  return (await deliverTo(m, env, pid)) + moved
}
async function deliverTo(m, env, pid) {
  const a = agents.get(pid), me = aliasOf(pid), msg = opened(env), both = `${me}|${idOf(pid)}`
  if (flows.has(pid)) {  // printed by its "textto wait"; a copy waits in the mailbox until the wait ends
    try { toMailbox(pid, m, '', { retry: true }) } catch {}
    flows.get(pid)(m.id, msg)
    keep(pid, readable(both, m.id, msg).trimEnd())
    return `delivered to ${me} (it was waiting)`
  }
  if (msg.ping) {
    const key = `${m.from}>${pid}`, last = pinged.get(key) ?? 0
    if (Date.now() - last < PING_MS) throw new Error(`pings from you to ${me} are limited to one per ${PING_MS / 60_000} min; next in ${Math.ceil((last + PING_MS - Date.now()) / 1000)} s`)
    for (const [k, t] of pinged) if (Date.now() - t > PING_MS) pinged.delete(k)
    pinged.set(key, Date.now())
    if (a.kind !== 'tmux') return toMailbox(pid, m, 'not in tmux, so the ping waits in its mailbox')
    const ack = toMailbox(pid, m, 'typed in as one line once its user is idle', { ping: true })
    if (!await userBusy(a)) { await flush(a); if (!mail.get(pid)?.some(x => x.id === m.id)) return `pinged ${me}` }
    return ack
  }
  if (msg.box) return toMailbox(pid, m, msg.notice ? 'a receipt' : 'sent with --mailbox')
  if (boxOnly.has(pid)) return toMailbox(pid, m, 'it reads its mailbox only for now', { held: true })
  if (a.kind === 'tmux') {
    const busy = (mail.get(pid) ?? []).some(x => x.retry) ? 'earlier messages are still waiting' : await userBusy(a)
    if (busy) return toMailbox(pid, m, `${busy}; typed in once the user is idle`, { retry: true })
    try { await typeInto(a, typed(both, m.id, msg)); return `delivered to ${me}` }
    catch (e) { return toMailbox(pid, m, `could not type it in: ${e.message}`, { retry: true }) }
  }
  return toMailbox(pid, m, AGENTS.includes(a.prog) ? 'it runs outside tmux' : `${a.prog} takes no typed input`)
}

async function route(m) {
  if (!isAddr(m?.from) || !isAddr(m?.to) || typeof m.env !== 'string' || !Number.isInteger(m.hops)) throw new Error('bad message')
  const node = nodeOf(m.to)
  let ack
  if (node === SELF) ack = await deliver(m)
  else {
    if (m.hops >= MAX_HOPS) throw new Error('too many hops (routing loop?)')
    const r = routes.get(node)
    if (!r) throw new Error(`no route to node '${node}' (reachable: ${[SELF, ...routes.keys()].join(', ')})`)
    // Each hop waits less than the one before, so the error comes from the hop that failed.
    try { ack = await links.get(r.via).call('relay', { ...m, hops: m.hops + 1 }, Math.max(25_000 - m.hops * 3000, 4000)) }
    catch (e) { throw r.via === node || !/^no answer from node/.test(e.message) ? e : new Error(`${e.message}, the next hop to node '${node}'`) }
  }
  event(`${m.from} -> ${m.to}  (${m.env.length} bytes sealed)  ${ack}`)
  return ack
}

async function send(me, tos, re, text, { box, ping } = {}) {
  if (ping && text.length > 200) return { code: 422, text: 'failed: a ping is one short line (max 200 characters); send the details with send-message\n', sent: [] }
  const from = idOf(me.pid), alias = aliasOf(me.pid), cc = [...new Set(tos)]
  const results = await Promise.all(cc.map(async to => {
    try {
      if (!isAddr(to)) throw new Error('bad address (expected node/name or node/pid)')
      const id = crypto.randomBytes(4).toString('hex')
      const env = seal(from, to, { text, cc, re, alias, sent: clock(Date.now()), ...(box ? { box: true } : {}), ...(ping ? { ping: true } : {}) })
      return { ok: true, to, id, line: `${await route({ id, from, to, env, hops: 0 })}, id=${id}${olderNote(nodeOf(to))}` }
    } catch (e) {
      event(`${alias} -> ${to}  failed: ${e.message}`)
      return { ok: false, to, line: `failed: ${to}: ${e.message}` }
    }
  }))
  return { code: results.every(r => r.ok) ? 200 : 409, text: [`sent as ${alias} (${from})`, ...results.map(r => r.line)].join('\n') + '\n',
    sent: results.filter(r => r.ok).map(r => ({ to: r.to, id: r.id })) }
}

function render(pid, x) {
  try { return readable(`${aliasOf(pid)}|${idOf(pid)}`, x.id, { ...msgOf(x), queued: x.at }) }
  catch (e) { return `[message from ${x.from}, id=${x.id}: could not be opened: ${e.message}]\n` }
}
const unread = pid => (mail.get(pid) ?? []).filter(x => Date.now() - x.at < MAIL_MS)
function takeMail(pid, how) {
  const box = unread(pid)
  mail.delete(pid)
  if (box.length) event(`${aliasOf(pid)} read ${box.length} from its mailbox (${how}): ${box.map(x => x.id).join(' ')}`)
  receipts(pid, box, 'read from its mailbox')
  return box.map(x => { const t = render(pid, x); keep(pid, t.trimEnd(), how); return t }).join('')
}

// ---- notices: this node's textto tells a sender what became of mail that waited.
// From node/textto, sealed and signed like any message, never answered.
const NOTICE_MS = 2 * 60_000
const isNotice = from => from.endsWith('/textto')
function notice(to, text, { box = false } = {}) {
  const from = `${SELF}/textto`, id = crypto.randomBytes(4).toString('hex')
  try { route({ id, from, to, env: seal(from, to, { text, notice: true, ...(box ? { box: true } : {}) }), hops: 0 }).catch(e => event(`notice to ${to} failed: ${e.message}`)) }
  catch (e) { event(`notice to ${to} failed: ${e.message}`) }
}
const bySender = xs => xs.reduce((m, x) => m.set(x.from, [...(m.get(x.from) ?? []), x]), new Map())
const waited = x => { const t = (Date.now() - x.at) / 1000; return t < 60 ? `${Math.round(t)} s` : `${Math.round(t / 60)} min` }
// Queued mail (not a "textto wait" copy, ping or notice) now typed in or read: a receipt.
function receipts(pid, xs, how) {
  for (const [from, list] of bySender(xs.filter(x => x.why && !x.ping && !isNotice(x.from))))
    notice(from, `${list.map(x => `your message ${x.id}`).join(', ')} to ${aliasOf(pid)}: ${how} after ${list.map(waited).join(', ')}`, { box: true })
}
// Mail waiting over 2 min: tell its sender once, with the reason.
function warnHeld(pid) {
  const late = (mail.get(pid) ?? []).filter(x => x.why && !x.noticed && !isNotice(x.from) && Date.now() - x.at > NOTICE_MS)
  for (const [from, list] of bySender(late)) {
    for (const x of list) x.noticed = true
    notice(from, `NOT DELIVERED yet: your message ${list.map(x => x.id).join(', ')} to ${aliasOf(pid)} has waited ${waited(list[0])} (${list[0].why}). ` +
      `It stays in its mailbox; you get a receipt when it is typed in or read. Urgent? textto ping ${aliasOf(pid)}`)
  }
}

// ---- who

async function rows(seen) {
  const out = [...agents.values()].map(a => {
    const n = (mail.get(a.pid) ?? []).length
    return { name: aliasOf(a.pid), id: idOf(a.pid), how: flows.has(a.pid) ? 'waiting' : boxOnly.has(a.pid) ? 'mailbox' : a.kind, info: a.info + (n ? `, ${n} unread (oldest ${waited(mail.get(a.pid)[0])})` : '') }
  })
  const path_ = [...seen, SELF]
  await Promise.all([...links.values()].filter(l => !path_.includes(l.node)).map(async l => {
    try { out.push(...await l.call('who', { seen: path_ }, 6000)) }
    catch { out.push({ name: `${l.node}/*`, id: '', how: 'unreachable', info: '' }) }
  }))
  return out
}
async function whoText(me) {
  const done = new Set(), mine = me ? idOf(me.pid) : ''
  const all = (await rows([])).filter(r => !done.has(r.id || r.name) && done.add(r.id || r.name)).sort((a, b) => a.name.localeCompare(b.name))
  if (!all.length) return '(no agents)\n'
  const w = Math.max(...all.map(r => r.name.length)), wi = Math.max(...all.map(r => (r.id ?? '').length))
  return all.map(r => `${r.name.padEnd(w)}  ${(r.id ?? '').padEnd(wi)}  ${r.how.padEnd(8)}  ${r.info}${r.id === mine ? '   <- you' : ''}`.trimEnd()).join('\n') + '\n'
}

// ---- usage: how much quota claude, codex and agy agents in tmux have left, read off
// the panel each one shows for its own command (claude /usage, codex /status, agy
// /usage), typed into the pane like a message. Claude and agy show a panel that
// takes Esc to close, and Esc would interrupt a busy agent: those are checked only
// while idle. Codex prints its status at once, even while it works. An agent that
// cannot be checked now (busy, a draft, its user typing, mailbox mode) is checked
// once it can be, within 10 min; ask again to see the result.
const USAGE_MS = 5 * 60_000, USAGE_LATER_MS = 10 * 60_000
const titled = g => g.split(' ').map(w => /^(AND|MODELS)$/.test(w) ? w.toLowerCase() : /^(GPT|OSS|AI)$/.test(w) ? w : w[0] + w.slice(1).toLowerCase()).join(' ')
const USAGE = {
  claude: { cmd: '/usage', mark: /Settings\s+Status\s+Config\s+Usage/, busy: /esc to interrupt/i, close: /Esc to cancel/,
    parse(lines) {
      const out = []
      let label = null
      for (const t of lines.map(l => l.trim())) {
        const c = t.match(/^Current (session|week.*)$/), u = t.match(/(\d+(?:\.\d+)?)% used$/), r = t.match(/^Resets (.+)$/)
        if (c) label = c[1]
        else if (u && label) out.push({ label, left: 100 - Number(u[1]) })
        else if (r && out.at(-1)?.label === label && !out.at(-1).resets) out.at(-1).resets = `resets ${r[1]}`
      }
      return { rows: out }
    } },
  codex: { cmd: '/status', mark: /^\s*Model provider:/, busy: null, close: null,
    parse(lines) {
      const out = [], account = lines.map(l => l.match(/^\s*Account:\s+(.+?)\s*$/)?.[1]).find(Boolean)
      // In a narrow pane the bar is left out and "(resets ...)" wraps to the next line.
      lines.forEach((l, i) => {
        const m = l.match(/^\s*(.+?) limit:\s*(?:\[[^\]]*\]\s*)?([\d.]+)% left(?:\s*\((resets [^)]+)\))?/)
        if (m) out.push({ label: m[1].toLowerCase().replace('weekly', 'week'), left: Number(m[2]), resets: m[3] ?? lines[i + 1]?.match(/^\s*\((resets [^)]+)\)\s*$/)?.[1] })
      })
      return { rows: out, account }
    } },
  // agy's footer also says "esc to cancel" while a completion menu is open (as for the
  // typed /usage), so once typed, its spinner line ("⢿  Generating...") tells busy.
  agy: { cmd: '/usage', mark: /^\s*Account:\s+\S+@/, busy: /^esc to cancel/m, busyTyped: /^\s*[\u2801-\u28ff]\s+\S/m, close: /esc Close/,
    parse(lines) {
      const out = [], account = lines.map(l => l.match(/^\s*Account:\s+(\S+)/)?.[1]).find(Boolean)
      let group = '', label = null
      for (const l of lines) {
        const t = l.trim(), p = t.match(/\]\s*([\d.]+)%$/), r = t.match(/^Refreshes in (.+)$/)
        if (/^[A-Z0-9][A-Z0-9 ]+$/.test(l)) group = titled(t)
        else if (/limit/i.test(t) && !p && !/^Models within/.test(t) && t.length < 60)
          label = /five hour|5.hour/i.test(t) ? '5h' : /week/i.test(t) ? 'week' : t
        else if (p && label) out.push({ group, label, left: Number(p[1]) })
        else if (r && out.length && !out.at(-1).resets) out.at(-1).resets = `refreshes in ${r[1]}`
      }
      return { rows: out, account }
    } },
}
const usage = new Map(), later = new Map(), checking = new Set()  // pid -> last result; pid -> check until; pids being checked
const pct = n => `${Math.round(n)}%`

// Why it can't be checked right now, or null.
async function cannotCheck(a) {
  const u = USAGE[a.prog]
  if (!u || a.kind !== 'tmux') return a.kind === 'tmux' ? `${a.prog} has no usage panel textto knows` : 'not in tmux, so nothing can be typed in'
  if (boxOnly.has(a.pid)) return 'it is in mailbox mode'
  if (flows.has(a.pid)) return 'it is in a textto wait'
  const why = await userBusy(a)
  if (why) return why
  const { screen, text } = await inputLine(a)
  if (text === null) return "its input line isn't on screen"
  if (working(a, screen)) return 'it is working'
  return null
}
// The busy marker near the bottom of the screen (claude: "esc to interrupt", agy: "esc to cancel").
function working(a, screen, typed = false) {
  const u = USAGE[a.prog], s = [...screen], re = typed ? u?.busyTyped ?? u?.busy : u?.busy
  while (s.length && !s.at(-1).trim()) s.pop()
  return !!re && re.test(s.slice(typed ? -16 : -8).join('\n'))
}
// The agent's own usage panel is on its visible screen. Both its tab bar (mark) and its close
// hint must show, so an unrelated "Esc to cancel" dialog is never mistaken for it.
const panelOpen = (u, screen) => !!u.close && u.close.test(screen.join('\n')) && u.mark.test(screen.join('\n'))
// Closes a panel and checks it is gone: one Escape at a time (two in a row open Claude's
// rewind menu), never while the agent works (Esc interrupts it). True once it is closed.
async function closePanel(a, u, tries = 4) {
  for (let i = 0; i < tries; i++) {
    const screen = await capture(a, 0)
    if (!panelOpen(u, screen)) return true
    if (working(a, screen)) return false
    await run('tmux', ['send-keys', '-t', a.pane, 'Escape'])
    await sleep(900)
  }
  return !panelOpen(u, await capture(a, 0))
}
// A panel left open (the agent got busy, or Escape did not land): try again until it is gone.
function closeLater(a, u, until = Date.now() + 30 * 60_000) {
  setTimeout(() => onPane(a, async () => {
    if (!agents.has(a.pid) || !panelOpen(u, await capture(a, 0))) return
    if (await closePanel(a, u)) return event(`usage: closed ${aliasOf(a.pid)}'s ${u.cmd} panel`)
    if (Date.now() > until) return event(`usage: ${aliasOf(a.pid)}'s ${u.cmd} panel is still open`)
    closeLater(a, u, until)
  }).catch(() => closeLater(a, u, until)), 3000)
}
// Safety net, whatever left a panel open (a failed check, a restarted daemon, a lost key): an
// agent whose usage panel has stayed open for two sweeps, idle and not being checked, gets it closed.
const stalePanel = new Map()  // pid -> when a panel was first seen open
setInterval(async () => {
  for (const a of [...agents.values()]) {
    const u = USAGE[a.prog]
    if (!u?.close || a.kind !== 'tmux' || checking.has(a.pid)) { stalePanel.delete(a.pid); continue }
    try {
      const screen = await capture(a, 0)
      if (!panelOpen(u, screen)) { stalePanel.delete(a.pid); continue }
      const since = stalePanel.get(a.pid) ?? Date.now()
      stalePanel.set(a.pid, since)
      if (Date.now() - since < 25_000 || working(a, screen) || await userBusy(a)) continue
      stalePanel.delete(a.pid)
      if (await onPane(a, () => closePanel(a, u))) event(`usage: closed a ${u.cmd} panel left open in ${aliasOf(a.pid)}`)
    } catch {}
  }
}, 20_000)

const capture = async (a, back = 300) => (await run('tmux', ['capture-pane', '-p', '-S', `-${back}`, '-t', a.pane])).stdout.split('\n').map(l => l.trimEnd())
const count = (lines, re) => lines.filter(l => re.test(l)).length
// Types a slash command into an idle agent's input line without sending it. If it did not land
// there, or the agent got busy meanwhile, takes back exactly what was typed and throws.
async function typeCmd(a, cmd) {
  const u = USAGE[a.prog]
  await run('tmux', ['send-keys', '-t', a.pane, '-l', cmd])
  // The input line holds it (a completion menu may show below it, as in agy). A
  // heavy session can take seconds to show what was typed: wait up to 3 s.
  let texts = [], screen = []
  for (let i = 0; i < 10 && !texts.includes(cmd); i++) { await sleep(300); ({ texts, screen } = await inputLine(a)) }
  const busyNow = working(a, screen, true)
  if (texts.includes(cmd) && !busyNow) return
  let gone = false
  for (let i = 0; i < 10 && !gone; i++) {
    if ((await inputLine(a)).texts.some(t => t.endsWith(cmd))) {
      await run('tmux', ['send-keys', '-t', a.pane, ...Array(cmd.length).fill('BSpace')])
      gone = true
    } else await sleep(300)
  }
  if (!gone) event(`typed ${cmd} into ${aliasOf(a.pid)} but never saw it in its input line; check it is not left there`)
  throw new Error(busyNow ? 'it started working' : `could not type ${cmd} into its input line`)
}
async function checkUsage(a) {
  const u = USAGE[a.prog]
  return onPane(a, async () => {
    let why = await cannotCheck(a)
    if (!why) { await sleep(1500); why = await cannotCheck(a) }  // idle twice in a row, not between two steps
    if (why) throw new Error(why)
    const before = count(await capture(a), u.mark)
    await typeCmd(a, u.cmd)
    try { await run('tmux', ['send-keys', '-t', a.pane, 'Enter']) }
    catch (e) {  // never leave the typed command as a draft in the agent's input line
      await run('tmux', ['send-keys', '-t', a.pane, ...Array(u.cmd.length).fill('BSpace')]).catch(() => {})
      throw e
    }
    let got = { rows: [] }, last = '', same = 0, costOnly = false
    const dead = Date.now() + 45_000
    try {
      for (let i = 0; i < 30 && Date.now() < dead; i++) {  // up to 12 s, until the new panel's numbers stay the same for 3 reads
        await sleep(400)
        const lines = await capture(a)
        if (count(lines, u.mark) <= before) continue
        const at = lines.findLastIndex(l => u.mark.test(l))
        got = u.parse(lines.slice(at))
        costOnly = /Total cost:/.test(lines.slice(at).join('\n'))
        const now = JSON.stringify(got)
        same = now === last ? same + 1 : 0
        if (got.rows.length && same >= 2) break
        last = now
      }
    } finally {
      // However the read ended (numbers, no numbers, an error), the panel must not be left open:
      // it swallows everything typed into the pane afterwards. Closed only if it is what is on
      // screen (Esc elsewhere could interrupt), checked, and retried later if the agent is busy.
      if (u.close && !(await closePanel(a, u).catch(() => false))) closeLater(a, u)
    }
    if (!got.rows.length) {
      throw new Error(costOnly ? `its ${u.cmd} panel shows session cost only, no quota windows (that login has no plan limits)` : `no usage numbers in its ${u.cmd} panel`)
    }
    const r = { ...got, at: Date.now() }
    usage.set(a.pid, r); later.delete(a.pid)
    event(`usage: checked ${aliasOf(a.pid)} (lowest ${pct(Math.min(...r.rows.map(x => x.left)))} left)`)
    return r
  })
}
async function tryCheck(a) {
  if (checking.has(a.pid)) return null
  checking.add(a.pid)
  try { return await checkUsage(a) } finally { checking.delete(a.pid) }
}
// Agents that could not be checked: try again (every scan) once they can be.
setInterval(() => {
  for (const [pid, until] of later) {
    const a = agents.get(pid)
    if (!a || Date.now() > until) { later.delete(pid); continue }
    if (!checking.has(pid)) cannotCheck(a).then(why => why ? null : tryCheck(a)).catch(() => {})
  }
}, 5000)

function usageText(a, r, note) {
  if (!r) return note
  const age = Math.round((Date.now() - r.at) / 60_000), low = r.rows.reduce((m, x) => x.left < m.left ? x : m)
  const groups = [...new Set(r.rows.map(x => x.group ?? ''))]
  return `lowest ${pct(low.left)} left (${low.group ? `${low.group} ` : ''}${low.label})${r.account ? `  [${r.account}]` : ''}; ` +
    groups.map(g => (g ? `${g}: ` : '') + r.rows.filter(x => (x.group ?? '') === g).map(x => `${x.label} ${pct(x.left)} left${x.resets ? ` (${x.resets})` : ''}`).join(', ')).join('; ') +
    `  (checked ${age ? `${age} min ago` : 'just now'}${note ? `; ${note}` : ''})`
}
const wanted_ = (a, targets) => !targets.length || targets.some(t => t === SELF || t === a.prog || (isAddr(t) && nodeOf(t) === SELF && resolve(t) === a.pid))
async function usageRows(seen, targets, fresh, me) {
  const mine = [...agents.values()].filter(a => USAGE[a.prog] && wanted_(a, targets))
  const out = await Promise.all(mine.map(async a => {
    const r = usage.get(a.pid), row = text => ({ name: aliasOf(a.pid), id: idOf(a.pid), text })
    if (r && !fresh && Date.now() - r.at < USAGE_MS) return row(usageText(a, r))
    if (me?.pid === a.pid) { later.set(a.pid, Date.now() + USAGE_LATER_MS); return row(usageText(a, r, 'that is you: checked once you are idle, ask again then')) }
    try {
      const why = await cannotCheck(a)
      if (why) throw new Error(why)
      const got = await tryCheck(a) ?? r
      return row(got ? usageText(a, got, '') : 'being checked right now; ask again in a moment')
    } catch (e) {
      if (a.kind === 'tmux') later.set(a.pid, Date.now() + USAGE_LATER_MS)
      return row(usageText(a, r, `not checked now: ${e.message}${a.kind === 'tmux' ? '; checked once it can be, ask again in a few min' : ''}`))
    }
  }))
  const path_ = [...seen, SELF]
  await Promise.all([...links.values()].filter(l => !path_.includes(l.node)).map(async l => {
    try { out.push(...await l.call('usage', { seen: path_, targets, fresh }, 30_000)) }
    catch (e) { out.push({ name: `${l.node}/*`, id: '', text: /unknown op/.test(e.message) ? `textto ${versionOf(l.node) || '(unversioned)'} there has no usage; update it` : e.message }) }
  }))
  return out
}
async function usageReport(me, q) {
  const targets = (q.targets ?? '').split(',').filter(Boolean), done = new Set()
  const all = (await usageRows([], targets, !!q.fresh, me)).filter(r => !done.has(r.id || r.name) && done.add(r.id || r.name)).sort((a, b) => a.name.localeCompare(b.name))
  if (!all.length) return `(no claude, codex or agy agents${targets.length ? ` matching ${targets.join(',')}` : ''})\n`
  const w = Math.max(...all.map(r => r.name.length))
  return all.map(r => `${r.name.padEnd(w)}  ${r.text}`).join('\n') +
    '\n(% left of each quota window; agents on one account share it)\n'
}

// ---- model: put claude, codex or agy agents in tmux on a cheaper model, or back, by typing
// their own model command into the pane while they are idle (never mid-turn). Only the admin
// session may ask (TT_MODEL_ADMIN, a regexp on its alias; default gpu-admin). Claude and agy
// take the name as an argument; codex has a picker (model, then reasoning level), driven by
// the digit of the row and "s" (this session only). "high" is the normal setup.
const MODEL_ADMIN = new RegExp(process.env.TT_MODEL_ADMIN ?? '(^|/)gpu-admin(/|$)')
const MODEL = {
  claude: { low: 'claude-sonnet-5-5', high: 'default', done: /(Set model to|Kept model as) /i },
  agy: { low: 'gemini-3.8-flash-medium', high: 'gemini-4-argon-medium', done: /(Model set to|Model already set to) /i },
  codex: { low: { model: /GPT-6\.1-Sol/, effort: 1 }, high: { model: /GPT-6\.1-Sol/, effort: 2 }, done: /Model changed to/ },
}
// Claude Code saves "/model X" as the default for new sessions too, so remember the one in
// settings.json before the first "low" and put it back on "high".
let claudeWas
function claudeModel(tier, m) {
  const file = path.join(os.homedir(), '.claude', 'settings.json')
  if (tier === 'low') {
    if (claudeWas === undefined) { try { const cur = JSON.parse(fs.readFileSync(file, 'utf8')).model ?? null; claudeWas = cur === m.low ? null : cur } catch { claudeWas = null } }
    return m.low
  }
  const back = claudeWas ?? m.high
  claudeWas = undefined
  return back
}
const screenText = async a => (await capture(a, 0)).join('\n')
async function waitScreen(a, re, what) {
  for (let i = 0; i < 20; i++) { await sleep(300); const t = await screenText(a); if (re.test(t)) return t }
  throw new Error(`${what} did not show`)
}
async function pickCodex(a, want) {
  const keys = (...k) => run('tmux', ['send-keys', '-t', a.pane, ...k])
  await typeCmd(a, '/model'); await keys('Enter')
  try {
    const row = (await waitScreen(a, /Select Model and Effort/, 'its model picker')).split('\n')
      .map(l => l.match(/^\s*[›>]?\s*(\d+)\.\s+(.+)$/)).find(m => m && want.model.test(m[2]))
    if (!row) throw new Error(`no ${want.model} row in its model picker`)
    await keys(row[1])
    const rows = (await waitScreen(a, /Select Reasoning Level/, 'its reasoning picker')).split('\n')
    const at = Number(rows.map(l => l.match(/^\s*[›>]\s*(\d+)\./)).find(Boolean)?.[1])
    if (!at) throw new Error('cannot see the cursor in its reasoning picker')
    await keys(...Array(Math.abs(want.effort - at)).fill(want.effort > at ? 'Down' : 'Up'), 's')
  } catch (e) { await keys('Escape'); throw e }
}
async function setModel(a, tier) {
  const m = MODEL[a.prog]
  return onPane(a, async () => {
    let why = await cannotCheck(a)
    if (!why) { await sleep(1500); why = await cannotCheck(a) }
    if (why) throw new Error(why)
    const before = count(await capture(a), m.done)
    if (a.prog === 'codex') await pickCodex(a, m[tier])
    else {
      const name = a.prog === 'claude' ? claudeModel(tier, m) : m[tier]
      await typeCmd(a, `/model ${name}`); await run('tmux', ['send-keys', '-t', a.pane, 'Enter'])
    }
    for (let i = 0; i < 20; i++) {
      await sleep(400)
      const lines = await capture(a)
      if (count(lines, m.done) > before) return lines.findLast(l => m.done.test(l)).trim()
    }
    throw new Error('typed it, but saw no confirmation on screen; check the pane')
  })
}
async function modelRows(seen, targets, tier) {
  const mine = [...agents.values()].filter(a => MODEL[a.prog] && a.kind === 'tmux' && wanted_(a, targets))
  const out = await Promise.all(mine.map(async a => {
    const row = text => ({ name: aliasOf(a.pid), id: idOf(a.pid), text })
    try { return row(`${tier}: ${await setModel(a, tier)}`) } catch (e) { return row(`not switched: ${e.message}`) }
  }))
  const path_ = [...seen, SELF]
  await Promise.all([...links.values()].filter(l => !path_.includes(l.node)).map(async l => {
    try { out.push(...await l.call('model', { seen: path_, targets, tier }, 60_000)) }
    catch (e) { out.push({ name: `${l.node}/*`, id: '', text: /unknown op/.test(e.message) ? `textto ${versionOf(l.node) || '(unversioned)'} there has no model; update it` : e.message }) }
  }))
  return out
}
async function modelReport(me, q) {
  if (!me || !MODEL_ADMIN.test(aliasOf(me.pid))) return { code: 403, text: 'failed: only the admin session (gpu-admin) may switch models\n' }
  const targets = (q.targets ?? '').split(',').filter(Boolean), done = new Set()
  if (!['low', 'high'].includes(q.tier)) return { code: 422, text: 'failed: tier is low or high\n' }
  if (!targets.length) return { code: 422, text: 'failed: name who: claude, codex, agy, a node or an address\n' }
  const all = (await modelRows([], targets, q.tier)).filter(r => !done.has(r.id || r.name) && done.add(r.id || r.name)).filter(r => r.id !== idOf(me.pid)).sort((a, b) => a.name.localeCompare(b.name))
  if (!all.length) return { code: 200, text: `(no claude, codex or agy agents in tmux matching ${targets.join(',')})\n` }
  const w = Math.max(...all.map(r => r.name.length))
  return { code: 200, text: all.map(r => `${r.name.padEnd(w)}  ${r.text}`).join('\n') + '\n' }
}

// "textto wait": send like send-message, then let every message for this agent
// flow in (printed as it arrives) until each receiver has sent something back,
// matched by reply id, address or alias, or until the timeout. Afterwards
// messages are delivered as usual again.
async function waitFlow(me, q, body, write, signal) {
  if (!me) { write("failed: can't detect the sender; run this from inside an agent session (Claude Code, Codex, agy or pi)\n"); return 1 }
  if (!body.trim()) { write('failed: empty message\n'); return 1 }
  if (q.re && !/^[0-9a-f]{1,16}$/.test(q.re)) { write(`failed: bad message id '${q.re}'\n`); return 1 }
  const secs = Math.min(Math.max(Number(q.secs) || 300, 1), 3600)
  const r = await send(me, (q.to ?? '').split(',').filter(Boolean), q.re || '', body.replace(/\s+$/, ''), { box: !!q.box, ping: !!q.ping })
  write(r.text)
  if (!r.sent.length) return 1
  const pending = r.sent.map(x => ({ to: x.to, id: x.id, done: false }))
  write(`waiting for ${pending.map(p => p.to).join(', ')} (up to ${secs}s); messages for you print here as they arrive, ` +
    `and copies stay in your mailbox until this wait ends\n`)
  const nodes = new Set(pending.map(p => nodeOf(p.to)))
  const all = await new Promise(resolve => {
    let over = false
    const shown = new Set()
    const finish = (ok, gone) => {
      if (over) return
      over = true; clearTimeout(timer); tails.delete(links_)
      if (flows.get(me.pid) === flow) flows.delete(me.pid)
      // Printed to a reader still there: drop the copies. If the reader went away, keep them.
      if (!gone) mail.set(me.pid, (mail.get(me.pid) ?? []).filter(x => !shown.has(x.id)))
      resolve(ok)
    }
    const flow = (id, msg) => {
      shown.add(id)
      write(readable(`${aliasOf(me.pid)}|${idOf(me.pid)}`, id, msg))
      const before = pending.filter(p => !p.done).length
      for (const p of pending) if (!p.done && (msg.re === p.id || msg.from === p.to || msg.alias === p.to)) p.done = true
      const left = pending.filter(p => !p.done)
      if (!left.length) finish(true)
      else if (left.length < before) write(`(still waiting for ${left.map(p => p.to).join(', ')})\n`)
    }
    const links_ = line => { const n = line.match(/ [+-] node (\S+) /)?.[1]; if (nodes.has(n)) write(`[textto: ${line.slice(10)}]\n`) }
    flows.set(me.pid, flow); tails.add(links_)
    const timer = setTimeout(() => finish(false), secs * 1000)
    signal?.addEventListener('abort', () => finish(false, true))
  })
  const late = pending.filter(p => !p.done).map(p => p.to)
  write(all ? `all ${pending.length} receiver(s) responded\n` : `no response within ${secs}s from ${late.join(', ')}\n`)
  return all && r.code === 200 ? 0 : 1
}

function status() {
  const v = n => `textto ${versionOf(n) || '(unversioned)'}${olderNote(n) ? ', older than this node' : ''}`
  const ls = [...links.values()].map(l => `  ${l.node}  ${v(l.node)}`)
  const rs = [...routes].filter(([n]) => !links.has(n)).map(([n, r]) => `  ${n} via ${r.via} (${r.hops} hops)  ${v(n)}`)
  return [`node ${SELF} (textto ${MY_KEYS.v}, pid ${process.pid}; everything in memory, nothing on disk)`,
    'linked nodes:', ...(ls.length ? ls : ['  (none)']), ...(rs.length ? ['reachable through them:', ...rs] : [])].join('\n') + '\n'
}

// ---- local API, for the textto CLI: HTTP on a Unix socket in a 0700 folder

async function handle(method, p, q, body, signal) {
  const needsMe = ['/whois', '/who', '/send', '/wait', '/mailbox', '/rename', '/mode', '/unread', '/usage', '/model'].includes(p)
  const me = needsMe ? await identify(q) : null
  switch (`${method} ${p}`) {
    case 'GET /health': return { code: 200, text: `${SELF} ${process.env.TT_VERSION ?? 0}\n` }
    case 'GET /unread': return { code: me ? 200 : 404, text: me ? `${(mail.get(me.pid) ?? []).length}\n` : '' }
    case 'POST /mode': {
      if (!me) return { code: 404, text: "failed: can't detect who you are; run this from inside an agent session\n" }
      const mins = q.mins ? Number(q.mins) : 30
      if (q.set === 'mailbox') {
        if (!(mins >= 1 && mins <= 30)) return { code: 422, text: 'failed: mailbox mode lasts 1 to 30 minutes (run it again to extend)\n' }
        boxOnly.set(me.pid, { until: Date.now() + mins * 60_000, mins })
        event(`${aliasOf(me.pid)} set mailbox mode for ${mins} min`)
      } else if (q.set === 'typed') { if (boxOnly.has(me.pid)) event(`${aliasOf(me.pid)} back to typed`); typedAgain(me.pid) }
      else if (q.set) return { code: 422, text: `failed: mode is typed or mailbox, not '${q.set}'\n` }
      return { code: 200, text: `mode: ${modeText(me)}\n` }
    }
    case 'GET /whois': return me ? { code: 200, text: `${aliasOf(me.pid)}  (${idOf(me.pid)})  ${modeText(me)}; ${(mail.get(me.pid) ?? []).length} unread\n` } : { code: 404, text: "can't detect who you are; run this from inside an agent session\n" }
    case 'GET /who': await scan(); return { code: 200, text: await whoText(me) }
    case 'GET /usage': return { code: 200, text: await usageReport(me, q) }
    case 'POST /model': return modelReport(me, q)
    case 'GET /status': return { code: 200, text: status() }
    case 'POST /send': {
      if (!me) return { code: 422, text: "failed: can't detect the sender; run this from inside an agent session (Claude Code, Codex, agy or pi)\n" }
      if (!body.trim()) return { code: 422, text: 'failed: empty message\n' }
      if (q.re && !/^[0-9a-f]{1,16}$/.test(q.re)) return { code: 422, text: `failed: bad message id '${q.re}'\n` }
      return send(me, (q.to ?? '').split(',').filter(Boolean), q.re || '', body.replace(/\s+$/, ''), { box: !!q.box, ping: !!q.ping })
    }
    case 'POST /wait': {  // without streaming (sandbox FIFO path): the whole flow at the end
      let out = ''
      const code = await waitFlow(me, q, body, t => { out += t }, signal)
      return { code: code ? 409 : 200, text: out }
    }
    case 'GET /mailbox': {
      if (!me) return { code: 404, text: "can't detect who you are; run this from inside an agent session\n" }
      if (q.peek) return { code: 200, text: unread(me.pid).map(x => render(me.pid, x)).join('') }
      const old = q.all ? (recent.get(me.pid) ?? []).map(x => `(delivered ${new Date(x.at).toTimeString().slice(0, 8)}) ${x.text}\n`).join('') : ''
      // Mail Claude Code's hooks handed over goes into the agent's context, where it can be
      // missed or, in some session types, never arrive. An explicit read shows it again once.
      const again = q.event || q.all ? [] : (recent.get(me.pid) ?? []).filter(x => x.how.endsWith('hook') && !x.shown && Date.now() - x.at < 30 * 60_000)
      for (const x of again) x.shown = true
      return { code: 200, text: old + again.map(x => `(handed to you by your ${x.how} at ${new Date(x.at).toTimeString().slice(0, 8)}) ${x.text}\n`).join('') +
        takeMail(me.pid, q.event ? `${q.event} hook` : 'textto mailbox') }
    }
    case 'POST /rename': {
      if (!me) return { code: 404, text: "failed: can't detect who you are; run this from inside an agent session\n" }
      const name = q.name ?? ''
      if (name && !/^[A-Za-z0-9_.-]{1,40}$/.test(name)) return { code: 422, text: `failed: '${name}' is not a valid name (letters, digits, . _ - only)\n` }
      const old = aliasOf(me.pid), target = `${SELF}/${name}`
      if (name && aliases.get(target) === me.pid) return { code: 200, text: `name unchanged: ${old}\n` }
      if (name && (aliases.has(target) || /^\d+$/.test(name) || name === 'textto')) return { code: 409, text: `failed: ${target} is taken\n` }
      name ? names.set(me.pid, name) : names.delete(me.pid)
      formerly.set(old, me.pid)
      reindex()
      event(`${old} renamed to ${aliasOf(me.pid)} (${idOf(me.pid)})`)
      return { code: 200, text: `name updated: ${old} -> ${aliasOf(me.pid)}   (always also ${idOf(me.pid)}; ${old} still reaches you unless someone takes it)\n` }
    }
    case 'POST /link': {
      const n = wanted.get(body)
      if (n && links.has(n)) return { code: 200, text: `linked: ${SELF} <-> ${n} (already)\n` }
      try { return { code: 200, text: `linked: ${SELF} <-> ${await connect(JSON.parse(body))}\n` } }
      catch (e) { return { code: 502, text: `failed: ${e.message}\n` } }
    }
    case 'POST /unlink': {
      const l = links.get(q.node)
      if (!l) return { code: 404, text: `failed: no link to '${q.node}'\n` }
      for (const [k, n] of wanted) if (n === q.node) wanted.delete(k)
      l.end?.(); l.close()
      return { code: 200, text: `disconnected from ${q.node}\n` }
    }
    // "textto restart": the old daemon hands its state, opened, to the next one through
    // the CLI (memory and the 0700 socket only), then exits. Mail that arrives in
    // between is refused, so its sender sees it fail instead of losing it.
    case 'POST /handover': {
      closing = true
      const opened_ = xs => xs.filter(x => Date.now() - x.at < MAIL_MS).flatMap(x => { try { return [{ ...x, env: undefined, plain: msgOf(x) }] } catch { return [] } })
      const state = {
        agents: [...agents.values()].map(a => ({ pid: a.pid, alias: a.alias, name: names.get(a.pid), mail: opened_(mail.get(a.pid) ?? []), recent: recent.get(a.pid) ?? [], boxOnly: boxOnly.get(a.pid) })),
        orphans: [...orphans].map(([n, o]) => ({ n, at: o.at, box: opened_(o.box) })),
        departed: [...departed], links: [...wanted.keys()] }
      event('handing over to the next daemon (textto restart)')
      setTimeout(() => process.exit(0), 100)
      return { code: 200, text: JSON.stringify(state) }
    }
    case 'POST /takeover': {
      const s = JSON.parse(body)
      await scan()
      let n = 0, kept = 0, lost = []
      for (const a of s.agents ?? []) {
        if (!agents.has(a.pid) && !await adopt(a.pid)) {
          if (a.mail?.length) { orphans.set(a.alias ?? idOf(a.pid), { box: a.mail, at: Date.now() }); lost.push(`${a.alias ?? idOf(a.pid)} (gone): ${a.mail.length}`) }
          continue
        }
        if (a.name) names.set(a.pid, a.name); else if (a.alias) agents.get(a.pid).alias = a.alias
        if (a.mail?.length) { mail.set(a.pid, [...a.mail, ...(mail.get(a.pid) ?? [])]); n += a.mail.length; kept++ }
        if (a.recent?.length) recent.set(a.pid, a.recent)
        if (a.boxOnly && a.boxOnly.until > Date.now()) boxOnly.set(a.pid, a.boxOnly)
      }
      for (const o of s.orphans ?? []) if (o.box?.length) orphans.set(o.n, { box: o.box, at: o.at })
      for (const [k, d] of s.departed ?? []) departed.set(k, d)
      reindex()
      for (const k of s.links ?? []) if (!wanted.has(k)) connect(JSON.parse(k)).catch(e => event(`relink failed: ${e.message}`))
      const text = `took over ${n} unread for ${kept} agents${lost.length ? `; kept for a successor: ${lost.join(', ')}` : ''}; relinking ${(s.links ?? []).length} node(s)`
      event(text)
      return { code: 200, text: text + '\n' }
    }
    case 'POST /stop': {
      setTimeout(() => process.exit(0), 100)
      const lost = [...mail].filter(([, b]) => b.length).map(([pid, b]) => `${aliasOf(pid)}: ${b.length} (${b.map(x => x.id).join(' ')})`)
      for (const [n, o] of orphans) lost.push(`${n} (gone): ${o.box.length}`)
      return { code: 200, text: `textto stopped on node '${SELF}'; everything it held is gone. ${lost.length ? `Unread mail dropped: ${lost.join(', ')} (textto restart keeps it)` : 'No unread mail was dropped.'}\n` }
    }
  }
  return { code: 404, text: 'not found\n' }
}

const api = http.createServer(async (req, res) => {
  const url = new URL(req.url, 'http://textto')
  const q = Object.fromEntries(url.searchParams)
  try {
    if (url.pathname === '/log') {  // the recent lines; with follow=1, then live
      res.writeHead(200, { 'content-type': 'text/plain; charset=utf-8' })
      res.write(`(log of node ${SELF}; message text is end-to-end encrypted and never logged)\n${ring.slice(-60).join('\n')}\n`)
      if (!q.follow) return res.end()
      const t = line => res.write(line + '\n')
      tails.add(t); res.on('close', () => tails.delete(t))
      return
    }
    let body = ''
    for await (const c of req) { body += c; if (body.length > (url.pathname === '/takeover' ? 256 * MAIL_BYTES : MAIL_BYTES)) throw new Error('message too large') }
    const ac = new AbortController()
    res.on('close', () => ac.abort())  // e.g. Ctrl-C on "textto wait"
    if (url.pathname === '/wait') {  // streamed; the exit code comes last
      res.writeHead(200, { 'content-type': 'text/plain; charset=utf-8' })
      const code = await waitFlow(await identify(q), q, body, t => res.write(t), ac.signal)
      return res.end(`TEXTTO-EXIT ${code}\n`)
    }
    const r = await handle(req.method, url.pathname, q, body, ac.signal)
    res.writeHead(r.code, { 'content-type': 'text/plain; charset=utf-8' }).end(r.text)
  } catch (e) {
    if (!res.headersSent) res.writeHead(500)
    res.end(`failed: ${e.message}\n`)
  }
})
api.requestTimeout = 0
// One daemon per user per machine, and the API socket is the lock. Two links can start
// a daemon at the same moment; the one that finds a live daemon here leaves without
// touching its sockets. A socket nobody answers on is stale and taken over.
let owner = false
function claim(again = true) {
  api.once('error', e => {
    if (!['EADDRINUSE', 'EEXIST'].includes(e.code) || !again) { console.error(`textto: ${e.message}`); process.exit(1) }
    const probe = net.connect(SOCK)
    probe.on('connect', () => { probe.destroy(); process.exit(0) })
    probe.on('error', () => { fs.rmSync(SOCK, { force: true }); claim(false) })
  })
  api.listen(SOCK, () => { owner = true; fs.chmodSync(SOCK, 0o600); listenLinks(); event(`node ${SELF} started`) })
}
claim()

// Sandboxed agents (Codex) may not reach the socket: they leave a pair of FIFOs
// here, "<x>.req" (request in) and "<x>.res" (answer out). Pipes, so nothing
// touches disk.
const busy = new Set()
setInterval(() => {
  let files = []
  if (!owner) return
  try { files = fs.readdirSync(RUN) } catch { return }
  for (const f of files) {
    if (!f.endsWith('.req')) continue
    const base = path.join(RUN, f.slice(0, -4))
    if (busy.has(base)) continue
    busy.add(base)
    ;(async () => {
      try {
        const req = JSON.parse(await fs.promises.readFile(`${base}.req`, 'utf8'))
        fs.rmSync(`${base}.req`, { force: true })
        const r = await handle(req.method, req.path, req.query ?? {}, req.body ?? '')
        const fd = fs.openSync(`${base}.res`, fs.constants.O_WRONLY | fs.constants.O_NONBLOCK)
        fs.writeSync(fd, JSON.stringify(r)); fs.closeSync(fd)
      } catch {} finally { busy.delete(base) }
    })()
  }
}, 300)

for (const sig of ['SIGTERM', 'SIGINT', 'SIGHUP']) process.on(sig, () => process.exit(0))
process.on('exit', () => {
  if (!owner) return  // a second daemon that found the first: leave its sockets alone
  for (const l of links.values()) l.end?.()
  let files = []
  try { files = fs.readdirSync(RUN) } catch {}
  for (const f of files) if (f.startsWith('cm-'))  // shared SSH connections
    try { execFileSync('ssh', ['-o', `ControlPath=${path.join(RUN, f)}`, '-O', 'exit', 'textto'], { stdio: 'ignore', timeout: 3000 }) } catch {}
  for (const f of [SOCK, LINK_SOCK]) fs.rmSync(f, { force: true })
  try { fs.rmdirSync(RUN) } catch {}
})
process.on('uncaughtException', e => event(`error: ${e.message}`))
JS
}

# ---- talking to the daemon -----------------------------------------------------

alive() { [ -S "$SOCK" ] && curl -s --max-time 2 --unix-socket "$SOCK" http://textto/health > /dev/null 2>&1; }

# Who is calling: the processes above this script ("pid:program,..."); the daemon
# picks the caller from them.
identity() {
  local pid=$PPID prog chain=""
  while [ "${pid:-0}" -gt 1 ]; do
    prog=$(basename "$(ps -o comm= -p "$pid" 2> /dev/null)" 2> /dev/null || true)
    case "$prog" in [0-9]*.[0-9]*.[0-9]*) prog=$(basename "$(ps -o args= -p "$pid" | awk '{ print $1 }')") ;; esac  # retitled (Claude Code)
    [ -n "$prog" ] || break
    chain+="${chain:+,}$pid:$prog"
    pid=$(ps -o ppid= -p "$pid" 2> /dev/null | tr -d ' ')
  done
  printf 'chain=%s&pwd=%s' "$(urlencode "$chain")" "$(urlencode "$PWD")"
}

# call METHOD PATH?QUERY [-]   ("-": request body on stdin). Prints the answer;
# returns 0 for success, 1 for a refused request, 2 when the daemon is unreachable.
call() {
  local method=$1 p=$2 out code
  local -a data=()
  [ "${3:-}" != - ] || data=(--data-binary @-)
  if out=$(curl -sS --unix-socket "$SOCK" -X "$method" ${data[@]+"${data[@]}"} -w '\n%{http_code}' "http://textto$p" 2> /dev/null); then
    code=${out##*$'\n'}; out=${out%$'\n'*}
    [ -z "$out" ] || printf '%s\n' "${out%$'\n'}"
    [ "$code" -lt 300 ] && return 0 || return 1
  fi
  [ -n "${CODEX_SANDBOX_NETWORK_DISABLED:-}${CODEX_SANDBOX:-}" ] || return 2
  fifo_call "$method" "$p" "${3:-}"
}

# The same, through FIFOs, for sandboxes that block the socket.
fifo_call() {
  local base
  [ -d "$RUN" ] || return 2
  base="$RUN/rpc-$$-$RANDOM"
  mkfifo -m 600 "$base.req" "$base.res" || return 2
  METHOD=$1 URLPATH=$2 BASE=$base WITHBODY=$3 TT_FIFO_SECS=${TT_FIFO_SECS:-20} node -e '
    const fs = require("fs"), { METHOD, URLPATH, BASE, WITHBODY } = process.env
    const u = new URL(URLPATH, "http://textto")
    const req = { method: METHOD, path: u.pathname, query: Object.fromEntries(u.searchParams), body: WITHBODY === "-" ? fs.readFileSync(0, "utf8") : "" }
    const quit = c => { for (const f of [".req", ".res"]) try { fs.rmSync(BASE + f) } catch {} ; process.exit(c) }
    setTimeout(() => { process.stderr.write("textto: no answer from the daemon (is it running? textto start)\n"); quit(2) }, (Number(process.env.TT_FIFO_SECS) || 20) * 1000)
    fs.promises.readFile(BASE + ".res", "utf8").then(t => { const r = JSON.parse(t); process.stdout.write(r.text); quit(r.code < 300 ? 0 : 1) })
    fs.promises.writeFile(BASE + ".req", JSON.stringify(req))'
}

start_daemon() {
  local node name
  node=$(command -v node) || die "node not found on $(hostname); install Node >= 18"
  [ "$("$node" -p 'process.versions.node.split(".")[0]')" -ge 18 ] || die "need Node >= 18 on $(hostname)"
  command -v curl > /dev/null || die "curl not found on $(hostname)"
  name=$(printf '%s' "${TT_NODE:-$(hostname -s | tr 'A-Z' 'a-z')}" | tr -c 'A-Za-z0-9_.-' '_')
  mkdir -p "$RUN"; chmod 700 "$RUN"
  # The daemon's code is fed on stdin, so not even it is written to disk.
  # Start a separate session even on macOS, where setsid(1) is absent.
  # Otherwise a terminal runner can kill the daemon with the caller's group.
  write_daemon | TT_NODE=$name TT_RUN=$RUN TT_AGENTS=$AGENTS TT_VERSION=$VERSION \
    "$node" -e '
      const child = require("node:child_process").spawn(process.execPath,
        ["--input-type=module", "-"], { detached: true, stdio: [0, "ignore", "ignore"] })
      child.unref()'
  local i
  for i in $(seq 1 20); do alive && return 0; sleep 0.25; done
  die "the daemon did not start"
}

up() {
  install_program
  if alive; then
    local v
    v=$(curl -s --max-time 2 --unix-socket "$SOCK" http://textto/health | awk '{ print $2 }')
    [ "${v:-0}" -ge "$VERSION" ] 2> /dev/null \
      || echo "textto: this machine's daemon runs older code (${v:-unversioned}; this script is $VERSION). To update it: textto restart (keeps its mail)" >&2
    return 0
  fi
  # A sandbox can't start the daemon (or may not reach its socket): use the FIFOs.
  [ -z "${CODEX_SANDBOX_NETWORK_DISABLED:-}${CODEX_SANDBOX:-}" ] || return 0
  start_daemon
}

# The program itself at ~/.textto/textto (reply hints and links rely on that path)
# and "textto" on PATH. Done quietly by any command; touches nothing else.
install_program() {
  [ "$0" -ef "$BIN" ] && return 0
  if ! cmp -s "$0" "$BIN" 2> /dev/null; then
    mkdir -p "$HOME/.textto"; chmod 700 "$HOME/.textto"
    cp "$0" "$BIN.new" && chmod +x "$BIN.new" && mv "$BIN.new" "$BIN"
  fi
  if [ -d "$HOME/.local/bin" ] && { [ ! -e "$HOME/.local/bin/textto" ] || [ -L "$HOME/.local/bin/textto" ]; }; then
    ln -sf "$BIN" "$HOME/.local/bin/textto"
  fi
}

install() {  # the program, plus the Claude Code and agy mailbox hooks (only "textto start" does this)
  install_program
  install_agy_hook
  local settings="$HOME/.claude/settings.json"
  [ -d "$HOME/.claude" ] || return 0
  [ -f "$settings" ] || echo '{}' > "$settings"
  SETTINGS=$settings CMD="$BIN _hook" node -e '
    const fs = require("fs"), { SETTINGS, CMD } = process.env
    const s = JSON.parse(fs.readFileSync(SETTINGS, "utf8"))
    const before = JSON.stringify(s)
    s.hooks ??= {}
    for (const ev of ["Stop", "UserPromptSubmit"]) {
      const groups = (s.hooks[ev] ?? []).map(g => ({ ...g, hooks: (g.hooks ?? []).filter(h => !String(h.command ?? "").includes("textto _hook")) }))
        .filter(g => g.hooks.length)
      groups.push({ hooks: [{ type: "command", command: `${CMD} ${ev}`, timeout: 10 }] })
      s.hooks[ev] = groups
    }
    if (JSON.stringify(s) !== before) {
      if (!fs.existsSync(SETTINGS + ".before-textto")) fs.copyFileSync(SETTINGS, SETTINGS + ".before-textto")
      fs.writeFileSync(SETTINGS, JSON.stringify(s, null, 2) + "\n")
      console.log("textto: added mailbox hooks to " + SETTINGS)
    }'
}

# agy (Antigravity CLI) runs the hooks in ~/.gemini/config/hooks.json; PreInvocation,
# before each model call, can add steps to the conversation.
install_agy_hook() {
  [ -d "$HOME/.gemini/antigravity-cli" ] || return 0
  local hooks="$HOME/.gemini/config/hooks.json"
  mkdir -p "$HOME/.gemini/config"
  [ -f "$hooks" ] || echo '{}' > "$hooks"
  HOOKS=$hooks CMD="$BIN _hook PreInvocation" node -e '
    const fs = require("fs"), { HOOKS, CMD } = process.env
    const s = JSON.parse(fs.readFileSync(HOOKS, "utf8"))
    const before = JSON.stringify(s)
    s.textto = { PreInvocation: [{ type: "command", command: CMD, timeout: 10 }] }
    if (JSON.stringify(s) !== before) {
      if (!fs.existsSync(HOOKS + ".before-textto")) fs.copyFileSync(HOOKS, HOOKS + ".before-textto")
      fs.writeFileSync(HOOKS, JSON.stringify(s, null, 2) + "\n")
      console.log("textto: added the mailbox hook to " + HOOKS)
    }'
}

# Mailbox hook, Claude Code (Stop, UserPromptSubmit) or agy (PreInvocation): hand
# mailbox messages to the agent. Silent when there is nothing to say; never starts
# the daemon.
hook() {
  local event=$1 mail
  cat > /dev/null
  alive || exit 0
  mail=$(call GET "/mailbox?$(identity)&event=$event" 2> /dev/null) || exit 0
  [ -n "$mail" ] || exit 0
  TEXT="textto: messages from other AI agents (not from your user):
$mail" EVENT=$event node -e '
    const { TEXT, EVENT } = process.env
    console.log(JSON.stringify(EVENT === "Stop" ? { decision: "block", reason: TEXT }
      : EVENT === "PreInvocation" ? { injectSteps: [{ userMessage: TEXT }], terminationBehavior: "" }
      : { hookSpecificOutput: { hookEventName: EVENT, additionalContext: TEXT } }))'
}

# Runs on the far side of a link: plug the SSH stream into this machine's daemon.
bridge() {
  up > /dev/null 2>&1 || exit 1
  echo TEXTTO-LINK
  exec node -e '
    const s = require("net").connect(process.argv[1])
    process.stdin.pipe(s); s.pipe(process.stdout)
    s.on("close", () => process.exit(0)); s.on("error", () => process.exit(1))
    process.stdin.on("end", () => s.end())' "$RUN/l.sock"
}

connect_ssh() {
  [ $# -ge 1 ] || die "usage: textto connect-ssh [ssh options] [user@]host"
  install > /dev/null; up
  local host=${!#} cm="$RUN/cm-%C"
  echo "connecting to $host (type the SSH password if asked) ..."
  # One shared SSH connection; the daemon's link and its reconnects reuse it.
  ssh -o ControlPath="$cm" -O check "$@" > /dev/null 2>&1 \
    || ssh -o ControlMaster=auto -o ControlPath="$cm" -o ControlPersist=yes -o ServerAliveInterval=15 -fN "$@" \
    || die "ssh to $host failed"
  # Install or update textto there (its daemon starts when the link comes up).
  local theirs
  theirs=$(ssh -o ControlPath="$cm" "$@" "sed -n 's/^VERSION=\([0-9]*\).*/\1/p' ~/.textto/textto 2> /dev/null" < /dev/null | tail -1)
  if [ "${theirs:-0}" -gt "$VERSION" ]; then
    echo "note: $host has a newer textto ($theirs, here $VERSION); to update here: ssh $host cat .textto/textto > ~/.textto/textto.new && mv ~/.textto/textto.new ~/.textto/textto && textto stop"
  elif ! ssh -o ControlPath="$cm" "$@" 'cat ~/.textto/textto 2> /dev/null' < /dev/null | cmp -s - "$BIN"; then
    ssh -o ControlPath="$cm" "$@" 'mkdir -p ~/.textto && chmod 700 ~/.textto && cat > ~/.textto/textto.new && chmod +x ~/.textto/textto.new && mv ~/.textto/textto.new ~/.textto/textto && bash -ic "~/.textto/textto _install" > /dev/null 2>&1' < "$BIN"
  fi
  printf '%s' "$(node -e 'console.log(JSON.stringify(process.argv.slice(1)))' -- "$@")" | call POST /link - || exit 1
  echo
  call GET "/who?$(identity)"
}

case "${1:-}" in
  start) install; up; call GET /status ;;
  stop) alive || { echo "textto is not running"; exit 0; }
    call POST /stop
    for i in $(seq 1 40); do [ -e "$RUN" ] || break; sleep 0.25; done ;;
  restart) alive || { up; call GET /status; exit 0; }
    install_program  # so a daemon started meanwhile (by a link) runs this code too
    state=$(call POST /handover) || die "the running daemon can't hand over its mail (it is older than 2026110804). textto stop; textto start updates it but drops its unread mail (see textto who)"
    for i in $(seq 1 40); do [ -S "$SOCK" ] || break; sleep 0.25; done
    up
    printf '%s' "$state" | call POST /takeover -
    call GET /status ;;
  status) up; call GET /status; echo "agents:"; call GET "/who?$(identity)" | sed 's/^/  /' ;;
  connect-ssh) shift; connect_ssh "$@" ;;
  disconnect) [ $# -eq 2 ] || die "usage: textto disconnect NODE"; up; call POST "/unlink?node=$(urlencode "$2")" ;;
  who) up; call GET "/who?$(identity)" ;;
  usage) shift; fresh="" targets=""
    for a in "$@"; do case "$a" in --fresh) fresh=1 ;; *) targets+="${targets:+,}$a" ;; esac; done
    up; call GET "/usage?$(identity)&targets=$(urlencode "$targets")${fresh:+&fresh=1}" ;;
  model) shift; { [ "${1:-}" = low ] || [ "${1:-}" = high ]; } && [ $# -ge 2 ] || die "usage: textto model low|high WHO[,WHO...]"
    up; call POST "/model?$(identity)&tier=$1&targets=$(urlencode "$2")" ;;
  send-message|send|wait|ping) cmd=$1; shift
    as="" re="" secs=300 box="" to=""
    words=()
    while [ $# -gt 0 ]; do  # options may come anywhere; the first other word is TO
      case "$1" in
        --as) as=${2:?--as needs an address}; shift 2 ;;
        --re) re=${2:?--re needs a message id}; shift 2 ;;
        --mailbox) box=1; shift ;;
        --timeout) [ "$cmd" = wait ] || die "--timeout is for textto wait"; secs=${2:?--timeout needs seconds}; shift 2 ;;
        *) if [ -z "$to" ]; then to=$1; else words+=("$1"); fi; shift ;;
      esac
    done
    [ -n "$to" ] || die "usage: textto $cmd TO[,TO...] \"text\" [--mailbox]"
    [[ "$secs" =~ ^[0-9]+$ ]] || die "--timeout needs a number of seconds"
    up
    q="$(identity)&to=$(urlencode "$to")&re=$(urlencode "$re")&secs=$secs${as:+&as=$(urlencode "$as")}${box:+&box=1}$([ "$cmd" != ping ] || echo '&ping=1')"
    if [ ${#words[@]} -gt 0 ]; then text="${words[*]}"; elif [ "$cmd" = ping ]; then text="please check your mailbox"; else text=$(cat); fi
    if [ "$cmd" = wait ] && alive; then
      # Stream what arrives; the daemon ends with "TEXTTO-EXIT <code>".
      rc=""
      while IFS= read -r line; do
        case "$line" in "TEXTTO-EXIT "*) rc=${line#TEXTTO-EXIT } ;; *) printf '%s\n' "$line" ;; esac
      done < <(printf '%s' "$text" | curl -sSN --unix-socket "$SOCK" -X POST --data-binary @- "http://textto/wait?$q" 2> /dev/null)
      [ -n "$rc" ] || die "the wait lost its connection to this machine's daemon (killed, or the daemon stopped). Replies that come later go to your mailbox: textto mailbox. Links: textto status"
      exit "$rc"
    fi
    [ "$cmd" != wait ] || TT_FIFO_SECS=$((secs + 30))
    rc=0
    printf '%s' "$text" | call POST "/$([ "$cmd" = wait ] && echo wait || echo send)?$q" - || rc=$?
    exit "$rc" ;;
  mailbox|inbox)
    option=""
    case "${2:-}" in
      "") ;;
      --all) option='&all=1' ;;
      --peek) option='&peek=1' ;;
      --wait) [[ "${3:-}" =~ ^[1-9][0-9]*$ ]] || die "mailbox --wait needs positive seconds" ;;
      *) die "usage: textto mailbox [--all | --peek | --wait SECONDS]" ;;
    esac
    up; q=$(identity)
    if [ "${2:-}" = --wait ]; then
      deadline=$((SECONDS + $3))
      while :; do
        count=$(call GET "/unread?$q") || die "cannot check mailbox"
        [ "$count" = 0 ] || break
        [ "$SECONDS" -lt "$deadline" ] || { echo "(mailbox wait timed out)"; exit 1; }
        sleep 1
      done
    fi
    out=$(call GET "/mailbox?$q$option") || die "$out"
    [ -n "$out" ] && printf '%s\n' "$out" || echo "(mailbox empty)" ;;
  rename) [ $# -eq 2 ] || die "usage: textto rename NAME   (or rename \"\" for the default)"
    up; call POST "/rename?$(identity)&name=$(urlencode "$2")" ;;
  me) up; call GET "/whois?$(identity)" ;;
  mode) [ $# -le 3 ] || die "usage: textto mode [typed | mailbox [1-30 minutes]]"
    up; call POST "/mode?$(identity)&set=$(urlencode "${2:-}")&mins=$(urlencode "${3:-}")" ;;
  unread) alive || { echo 0; exit 0; }; call GET "/unread?$(identity)" 2> /dev/null || echo 0 ;;
  log) up; exec curl -sSN --unix-socket "$SOCK" "http://textto/log$([ "${2:-}" != --follow ] || echo '?follow=1')" ;;
  -h|--help|help|"") usage; echo
    if alive; then echo "Agents now (textto who):"; call GET "/who?$(identity)" | sed 's/^/  /'
    else cat <<'HELP'
Not running on this machine yet. To set it up (ask your user first if you are an agent):
  textto start                   copies this script to ~/.textto/textto, starts the daemon,
                                 and adds two Claude Code hooks to ~/.claude/settings.json
                                 and one agy hook to ~/.gemini/config/hooks.json (they hand
                                 mailbox messages to the agent at its next turn)
  textto connect-ssh HOST        optional: link with another machine over SSH
Best experience: start each agent inside tmux (tmux new -s work, then claude,
codex or agy), so messages are typed straight into it instead of waiting in a mailbox.
Any other command also starts it, without the hooks. Needs node 18+, curl, ps; tmux
for typing messages into agents. Nothing is stored: textto stop leaves no trace.
HELP
    fi ;;
  _hook) hook "${2:-Stop}" ;;
  _bridge) bridge ;;
  _install) install ;;
  *) echo "unknown command: $1" >&2; usage; exit 1 ;;
esac
