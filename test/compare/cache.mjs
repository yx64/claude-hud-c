// The saved transcript state: a refresh that resumes from it must print exactly what the reference
// prints, which upstream resumes from a saved state of its own (transcript-cursors). Transcripts (copies
// of real ones, and synthetic ones mixing every line terminator) grow in place cut point by cut point: at
// line ends, inside lines, right after a \r, inside the three bytes of U+2028. At each step the test
// build, resuming, is compared with the reference reading the same bytes, and the saved state must sit
// right after the last \n, or where it sat before while what was parsed past it is less than a quarter of
// its size (see grow). Then the cases where a saved state must not be taken up: the file rewritten
// in its first bytes or just before the offset, replaced by another file, cut shorter, the state file
// damaged or cut short; two transcripts with one file name, whose states share a name; plus an
// unsupported case inside the saved part, a line that takes the clock, and the latest turn's tokens cut inside
// and between turns, and past the message ids tracked. A file rewritten in place
// keeps its identity and length, which upstream takes for an unchanged one: there the reference parses
// from the start, which is what the port does. Usage:
//   node cache.mjs <HudTestExe> <Reference> <WorkDir> [maxRealTranscripts]
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { checkTestBuild, matches, reference, run, runReference } from './common.mjs';

const [hudExe, refArg, workDirArg, maxArg] = process.argv.slice(2);
const ref = reference(refArg);
const workDir = path.resolve(workDirArg);
const maxReal = Number(maxArg ?? 8);
const realClaude = path.join(os.homedir(), '.claude');
fs.mkdirSync(workDir, { recursive: true });

// Everything the transcript feeds is shown; nothing that writes runtime files is.
const cfg = path.join(workDir, 'claude');
fs.mkdirSync(path.join(cfg, 'plugins', 'claude-hud'), { recursive: true });
fs.writeFileSync(path.join(cfg, 'plugins', 'claude-hud', 'config.json'), JSON.stringify({
  gitStatus: { enabled: false },
  display: { showTools: true, showSkills: true, showMcp: true, showAgents: true, showTodos: true, showSessionTokens: true, showLastTurnTokens: true,
    showCompactions: true,
    showAdvisor: true, showSessionStartDate: true, showLastResponseAt: true, showEffortLevel: true, showConfigCounts: true, modelSource: 'auto',
    toolsMaxVisible: 0, skillsMaxVisible: 0 },
}));
const NOW = Date.parse('2026-10-10T12:00:00Z');

let seq = 0;
const stats = { steps: 0, equal: 0, diff: 0, offsetWrong: 0, unsupported: 0 };
const failures = [];

// Upstream's saved states, which a reference run that must parse from the start goes without.
const cursors = path.join(cfg, 'plugins', 'claude-hud', 'data', 'transcript-cursors');

async function refresh(tp, cache, extraEnv = {}, freshReference = false) {
  if (freshReference) fs.rmSync(cursors, { recursive: true, force: true });
  const input = JSON.stringify({ session_id: 's', transcript_path: tp, cwd: workDir, model: { id: 'claude-opus-5-5', display_name: 'Opus' },
    effort: { level: 'high' } });
  const env = { ...process.env, CLAUDE_CONFIG_DIR: cfg, HUD_FAKE_NOW_MS: String(NOW), HUD_FAKE_MEM: '17179869184:5368709120', ...extraEnv };
  delete env.COLUMNS;
  const rc = await run(hudExe, [], { ...env, HUD_CACHE_DIR: cache }, input);
  const rn = await runReference(ref, { ...env, HUD_CACHE_DIR: `${cache}-reference` }, input);
  checkTestBuild(hudExe, ref, rc, rn);
  return { rc, rn };
}

// Same output, or both builds report the same unsupported case (common.mjs: matches).
function compare(label, { rc, rn }) {
  stats.steps++;
  if (rc.code === 3) stats.unsupported++;
  if (rc.code === 3 && ref.kind === 'upstream') return true;
  const same = matches(ref, rc, rn);
  if (same) stats.equal++;
  else {
    stats.diff++;
    if (failures.length < 20) failures.push({ label, code: [rc.code, rn.code], c: rc.out.toString(), n: rn.out.toString(), cerr: rc.err, nerr: rn.err });
  }
  return same;
}

// Right after the last \n of buf, the only line end.
const resumeOffset = (buf) => buf.lastIndexOf(0x0a) + 1;

// The offset recorded in the state saved for tp and the state's size, or null when there is none:
// <Cache>/<name>.bin for <name>.jsonl, the offset at byte 8 (transcript-state.c's Header).
function savedState(cache, tp) {
  const f = path.join(cache, `${path.basename(tp, '.jsonl')}.bin`);
  if (!fs.existsSync(f)) return null;
  const b = fs.readFileSync(f);
  return { off: Number(b.readBigUInt64LE(8)), size: b.length };
}

// Whether a line among the complete ones in bytes takes the refresh's clock: a user or assistant line
// without a time, with a tool_use or tool_result block that counts (transcript.c's on_line).
function takesClock(bytes) {
  const lines = bytes.toString('utf8').split('\n').slice(0, -1);
  return lines.some((l) => {
    let e;
    try { e = JSON.parse(l); } catch { return false; }
    if (!e || typeof e !== 'object' || Array.isArray(e) || (e.type !== 'user' && e.type !== 'assistant')) return false;
    const content = e.message && typeof e.message === 'object' ? e.message.content : undefined;
    if (!Array.isArray(content)) return false;
    const ts = e.timestamp;
    const at = !ts ? NaN : typeof ts === 'string' ? Date.parse(ts) : typeof ts === 'number' ? (Math.abs(ts) <= 8.64e15 ? ts : NaN) : typeof ts === 'boolean' ? 1 : NaN;
    return Number.isNaN(at) && content.some((b) => b && typeof b === 'object' &&
      ((b.type === 'tool_use' && b.id && b.name) || (b.type === 'tool_result' && b.tool_use_id)));
  });
}

// Where the saved state should be after a refresh of buf, given the state before it: right after the last
// \n, or, as parse_transcript in transcript.c decides, where it was, when that state was taken up (here
// every one, as the file only grows), what was parsed past it is less than a quarter of its size, and no
// line of that takes the clock.
function wantOffset(buf, before) {
  const want = resumeOffset(buf) || null;
  if (!before || want === null || want - before.off >= Math.floor(before.size / 4)) return want;
  return takesClock(buf.subarray(before.off, want)) ? want : before.off;
}

// Grows tp from nothing through the cut points, comparing at each step and checking where the state was
// saved (wantOffset). Given a tick, the frozen clock moves on by that much every step.
async function grow(name, bytes, cuts, tick = 0) {
  const tp = path.join(workDir, 't', `${name}.jsonl`);
  const cache = path.join(workDir, 'cache', `${name}-${seq++}`);
  fs.mkdirSync(path.dirname(tp), { recursive: true });
  fs.writeFileSync(tp, '');
  let at = 0;
  let step = 0;
  for (const cut of [...cuts, cuts[cuts.length - 1]]) {
    if (cut > at) fs.appendFileSync(tp, bytes.subarray(at, cut));
    at = cut;
    const before = savedState(cache, tp);
    compare(`${name} @${cut}`, await refresh(tp, cache, { HUD_FAKE_NOW_MS: String(NOW + tick * step++) }));
    const want = wantOffset(bytes.subarray(0, cut), before);
    const got = savedState(cache, tp)?.off ?? null;
    if (got !== want) {
      stats.offsetWrong++;
      if (failures.length < 20) failures.push({ label: `${name} @${cut}`, savedOffset: got, expected: want });
    }
  }
  return { tp, cache };
}

// ---- synthetic transcripts ----

const TERMS = ['\n', '\r\n', '\r', '\u2028', '\u2029'];
function synthetic(lines, termOf) {
  return Buffer.from(lines.map((l, i) => JSON.stringify(l) + termOf(i)).join(''), 'utf8');
}

function syntheticLines(n, t0 = Date.parse('2026-10-10T10:00:00Z')) {
  const ts = (i) => new Date(t0 + i * 1000).toISOString();
  const lines = [];
  for (let i = 0; i < n; i++) {
    const tool = ['Read', 'Edit', 'Bash', 'Grep', 'mcp__srv__call', 'Skill', 'Task', 'TodoWrite', 'TaskCreate', 'TaskUpdate'][i % 10];
    const input = tool === 'Skill' ? { skill: `skill-${i % 3}` }
      : tool === 'Task' ? { subagent_type: 'general', description: `job ${i} …─✓`, model: 'claude-haiku-4-5-20251001', run_in_background: i % 4 === 0 }
      : tool === 'TodoWrite' ? { todos: [{ content: `step ${i}`, status: 'completed' }, { content: `next ${i}`, status: 'in_progress' }] }
      : tool === 'TaskCreate' ? (i % 20 === 8 ? { subject: `task ${i}`, taskId: String(i) } : { subject: `task ${i}` })
      : tool === 'TaskUpdate' ? (i % 20 === 9 ? { taskId: String(i - 1), status: i % 60 === 9 ? 'deleted' : 'completed' }
        : { taskId: String(Math.floor(i / 10)), status: i % 40 === 19 ? 'deleted' : 'in_progress' })
      : tool === 'Bash' ? { command: `echo ${'x'.repeat(i % 40)}` }
      : { file_path: `C:\\work\\${'深'.repeat(i % 5)}file-${i}.txt`, pattern: 'a.*b' };
    lines.push({ type: 'assistant', timestamp: ts(i), requestId: `r${i}`, advisorModel: i % 7 === 0 ? 'claude-opus-4-7' : undefined,
      message: { id: `msg_${Math.floor(i / 2)}`, model: i % 5 === 0 ? 'claude-sonnet-4-5' : 'claude-opus-5-5',
        usage: { input_tokens: i, output_tokens: 2 * i, cache_creation_input_tokens: i % 3, cache_read_input_tokens: 100 * i },
        content: [{ type: 'tool_use', id: `toolu_${i}`, name: tool, input }] } });
    if (i % 3 !== 2) {
      const rejected = i % 20 === 14;
      lines.push({ type: 'user', timestamp: ts(i), toolUseResult: rejected ? 'User rejected tool use' : { status: i % 8 === 0 ? 'async_launched' : 'done' },
        message: { content: [{ type: 'tool_result', tool_use_id: `toolu_${i}`, is_error: i % 9 === 4 || rejected, content: 'ok' }] } });
    }
    if (i % 11 === 5) lines.push({ type: 'system', subtype: 'compact_boundary', timestamp: ts(i), compactMetadata: { postTokens: 1000 * i } });
    if (i % 13 === 6) lines.push({ type: 'queue-operation', operation: 'enqueue', timestamp: ts(i), content: `<tool-use-id>toolu_${i - 2}</tool-use-id><task-id>k${i}</task-id>` });
    if (i % 20 === 17) {
      lines.push({ type: 'user', timestamp: ts(i), origin: { kind: 'task-notification' },
        message: { role: 'user', content: `<task-notification><tool-use-id>toolu_${i - 1}</tool-use-id><task-id>k${i}</task-id></task-notification>` } });
    }
    if (i % 17 === 3) lines.push({ type: 'user', timestamp: ts(i), message: { content: `<local-command-stdout>Set effort level to ${i % 2 ? 'ultracode' : 'max'} (x)` } });
    // Prompts start turns, between the two records of one message id at times; the others continue the turn.
    if (i % 7 === 4) lines.push({ type: 'user', timestamp: ts(i), message: { content: i % 14 === 4 ? `prompt ${i}` : [{ type: 'text', text: `prompt ${i}` }] } });
    if (i % 9 === 7) lines.push({ type: 'user', timestamp: ts(i), [i % 2 ? 'isMeta' : 'isCompactSummary']: true, message: { content: `not a prompt ${i}` } });
    if (i % 6 === 1) lines.push({ type: 'assistant', timestamp: ts(i), message: { usage: { input_tokens: 5, output_tokens: 5 } } });
    if (i % 5 === 3) lines.push({ type: 'last-prompt', lastPrompt: `p ${i}` });
  }
  return lines;
}

// Every terminator's end, and the bytes either side of it; inside a three-byte terminator too.
function terminatorCuts(bytes) {
  const cuts = new Set();
  for (let j = 0; j < bytes.length; j++) {
    const b = bytes[j];
    if (b === 0x0a || b === 0x0d) [j, j + 1, j + 2].forEach((c) => cuts.add(c));
    if (b === 0xe2 && bytes[j + 1] === 0x80 && (bytes[j + 2] === 0xa8 || bytes[j + 2] === 0xa9)) [j + 1, j + 2, j + 3, j + 4].forEach((c) => cuts.add(c));
  }
  cuts.add(bytes.length);
  return [...cuts].filter((c) => c > 0 && c <= bytes.length).sort((a, b) => a - b);
}

for (let t = 0; t < TERMS.length + 1; t++) {
  const lines = syntheticLines(40);
  const bytes = synthetic(lines, (i) => (t < TERMS.length ? TERMS[t] : TERMS[i % TERMS.length]));
  const cuts = terminatorCuts(bytes).filter((_, k, all) => k % 3 === 0 || k === all.length - 1);
  await grow(`synthetic-${t}`, bytes, cuts);
}

// ---- real transcripts ----

const real = [];
const walk = (d) => {
  for (const e of fs.readdirSync(d, { withFileTypes: true })) {
    const p = path.join(d, e.name);
    if (e.isDirectory()) walk(p);
    else if (e.name.endsWith('.jsonl')) real.push(p);
  }
};
walk(path.join(realClaude, 'projects'));
real.sort((a, b) => fs.statSync(b).size - fs.statSync(a).size);
let seed = 11;
const pick = (n) => Math.floor((seed = (Math.imul(seed, 1103515245) + 12345) & 0x7fffffff) / 2147483648 * n);
for (const src of real.slice(0, maxReal)) {
  const bytes = fs.readFileSync(src);
  const ends = [];
  for (let j = 0; j < bytes.length; j++) if (bytes[j] === 0x0a) ends.push(j + 1);
  const cuts = new Set([bytes.length]);
  for (let k = 0; k < 6 && ends.length; k++) {
    const e = ends[pick(ends.length)];
    cuts.add(e);
    cuts.add(Math.max(1, e - 1 - pick(200)));
  }
  await grow(`real-${path.basename(src, '.jsonl')}`, bytes, [...cuts].sort((a, b) => a - b));
}

// ---- a saved state that must not be taken up ----

// The same length with a tool name the tools line shows changed, at a position that must fall in
// [lo, hi): where the change lands decides which check is being tested.
function rewriteAt(bytes, needle, at, lo, hi) {
  if (at < lo || at >= hi) throw new Error(`${needle} at ${at}, outside [${lo}, ${hi}): the case would not test what it says`);
  const copy = Buffer.from(bytes);
  Buffer.from(needle.replace('Read', 'Gret').replace('Edit', 'Edix')).copy(copy, at);
  return copy;
}

{
  const bytes = synthetic(syntheticLines(15), () => '\n');
  const { tp, cache } = await grow('invalidate', bytes, [bytes.length]);
  const read = '"name":"Read"', edit = '"name":"Edit"';
  // The two rewrites in place are the steps the reference must not resume.
  const steps = [
    ['first bytes rewritten', () => fs.writeFileSync(tp, rewriteAt(bytes, read, bytes.indexOf(read), 0, 4096 - read.length)), true],
    ['bytes before the offset rewritten', () => fs.writeFileSync(tp, rewriteAt(bytes, edit, bytes.lastIndexOf(edit), Math.max(4096, bytes.length - 4096), bytes.length)), true],
    ['file replaced', () => {
      const other = `${tp}.new`;
      fs.writeFileSync(other, rewriteAt(bytes, read, bytes.indexOf(read, bytes.length / 2), 0, bytes.length));
      fs.renameSync(other, tp);
    }],
    ['file cut shorter', () => fs.writeFileSync(tp, bytes.subarray(0, Math.floor(bytes.length / 2)))],
    ['state file damaged', () => {
      for (const f of fs.readdirSync(cache)) fs.writeFileSync(path.join(cache, f), Buffer.from('not a state'));
    }],
    ['state file cut short', () => {
      for (const f of fs.readdirSync(cache)) {
        const b = fs.readFileSync(path.join(cache, f));
        fs.writeFileSync(path.join(cache, f), b.subarray(0, Math.floor(b.length / 2)));
      }
    }],
  ];
  for (const [label, act, inPlace] of steps) {
    fs.writeFileSync(tp, bytes);
    compare(`invalidate: setup for ${label}`, await refresh(tp, cache, {}, true));
    act();
    compare(`invalidate: ${label}`, await refresh(tp, cache, {}, inPlace));
  }
}

// A replacing file whose bytes differ only between the two windows: only its file id tells.
{
  const filler = (k) => ({ type: 'last-prompt', lastPrompt: 'f'.repeat(5000), k });
  const bytes = synthetic([filler(1), ...syntheticLines(15), filler(2)], () => '\n');
  const { tp, cache } = await grow('replaced', bytes, [bytes.length]);
  const read = '"name":"Read"', other = `${tp}.new`;
  fs.writeFileSync(other, rewriteAt(bytes, read, bytes.indexOf(read), 4096, bytes.length - 4096 - read.length));
  fs.renameSync(other, tp);
  compare('replaced, differing only between the windows', await refresh(tp, cache));
}

// Two transcripts with one file name in different directories share a state file name: each must
// only ever resume its own state.
{
  const cache = path.join(workDir, 'cache', `same-name-${seq++}`);
  const a = path.join(workDir, 't', 'one', 'same.jsonl'), b = path.join(workDir, 't', 'two', 'same.jsonl');
  fs.mkdirSync(path.dirname(a), { recursive: true });
  fs.mkdirSync(path.dirname(b), { recursive: true });
  const bytesA = synthetic(syntheticLines(10), () => '\n');
  const bytesB = synthetic(syntheticLines(14, Date.parse('2026-10-09T08:00:00Z')), () => '\r\n');
  fs.writeFileSync(a, bytesA.subarray(0, bytesA.length / 2));
  fs.writeFileSync(b, bytesB.subarray(0, bytesB.length / 2));
  for (let k = 0; k < 3; k++) {
    if (k === 1) fs.appendFileSync(a, bytesA.subarray(bytesA.length / 2)), fs.appendFileSync(b, bytesB.subarray(bytesB.length / 2));
    compare(`same name, first, round ${k}`, await refresh(a, cache));
    compare(`same name, second, round ${k}`, await refresh(b, cache));
  }
}

// An unsupported case early in the file stays reported once that part comes from the saved state.
{
  const lines = syntheticLines(12);
  lines.splice(2, 0, { type: 'user', timestamp: 'October 10, 2026', message: { content: 'x' } });
  const bytes = synthetic(lines, () => '\n');
  await grow('unsupported', bytes, [Math.floor(bytes.length / 2), bytes.length]);
}

// An agent's tool line without a time takes the clock of the refresh parsing it, and a state is saved past
// it holding that clock, as upstream's does: with the clock moving on a minute every step, later
// refreshes show the time of the one that read the line.
{
  const lines = syntheticLines(8);
  const timeless = { type: 'assistant', message: { id: 'nt', content: [{ type: 'tool_use', id: 'toolu_nt', name: 'Task', input: { description: 'no time' } }] } };
  lines.splice(6, 0, timeless);
  const bytes = synthetic(lines, () => '\n');
  const lineStart = bytes.indexOf(Buffer.from(JSON.stringify(timeless)));
  await grow('timeless', bytes, [Math.floor(lineStart / 2), lineStart + 10, bytes.length], 60000);
}

// The latest turn's tokens across turns: cut inside a prompt, right after it while the turn is pending, inside
// and after the response that starts the next turn.
{
  const lines = syntheticLines(24);
  const bytes = synthetic(lines, () => '\n');
  const cuts = new Set([bytes.length]);
  for (const l of lines) {
    if (l.type !== 'user' || l.isMeta || l.isCompactSummary || l.origin || l.message.content?.[0]?.type === 'tool_result') continue;
    const start = bytes.indexOf(Buffer.from(JSON.stringify(l)));
    const end = bytes.indexOf(0x0a, start) + 1;
    const next = bytes.indexOf(Buffer.from('"usage"'), end);
    const nextEnd = bytes.indexOf(0x0a, next) + 1;
    [start + 7, end, next, nextEnd].forEach((c) => c > 0 && cuts.add(c));
  }
  await grow('turns', bytes, [...cuts].sort((a, b) => a - b));
}

// More message ids than are tracked: the oldest are evicted while the turn still holds them, first in a turn
// longer than what is tracked, then in a turn that logged them again, and the state is saved and resumed on
// either side of each.
{
  const t0 = Date.parse('2026-10-10T08:00:00Z');
  const ts = (i) => new Date(t0 + i * 1000).toISOString();
  const usage = (i) => ({ input_tokens: i % 7, output_tokens: 10 + (i % 13), cache_read_input_tokens: 1000 + i });
  const lines = [];
  const at = {};
  for (let i = 0; i < 4170; i++) {
    if (i === 4110 || i === 4125) at[`prompt ${i}`] = lines.push({ type: 'user', timestamp: ts(i), message: { content: `prompt ${i}` } });
    if (i === 4126) {
      at.relogged = lines.length;
      for (let k = 40; k < 60; k++) lines.push({ type: 'assistant', timestamp: ts(i), message: { id: `msg_e${k}`, usage: usage(k + 1) } });
    }
    at[i] = lines.length;
    lines.push({ type: 'assistant', timestamp: ts(i), message: { id: `msg_e${i}`, usage: usage(i) } });
    if (i % 500 === 250) lines.push({ type: 'assistant', timestamp: ts(i), message: { usage: usage(i) } });
  }
  const bytes = synthetic(lines, () => '\n');
  const starts = [0];
  for (let j = 0; j < bytes.length; j++) if (bytes[j] === 0x0a) starts.push(j + 1);
  const cuts = [starts[at[2000]], starts[at[4096]], starts[at[4097]], starts[at['prompt 4110']] - 9, starts[at['prompt 4110']],
    starts[at['prompt 4125']], starts[at.relogged + 10] + 20, starts[at[4126]], starts[at[4145]], bytes.length];
  await grow('evicted', bytes, cuts);
}

const report = path.join(workDir, 'cache-report.json');
fs.writeFileSync(report, JSON.stringify({ reference: ref, stats, failures }, null, 2));
console.log(`reference ${ref.kind} ${ref.path}`);
console.log(`steps ${stats.steps}, equal ${stats.equal}, diff ${stats.diff}, saved offset wrong ${stats.offsetWrong}, unsupported ${stats.unsupported}`);
console.log(`report: ${report}`);
process.exitCode = stats.diff || stats.offsetWrong || !stats.equal ? 1 : 0;
