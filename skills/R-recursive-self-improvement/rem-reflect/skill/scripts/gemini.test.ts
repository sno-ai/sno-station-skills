// Gemini (Antigravity CLI `agy` and Gemini CLI `gemini`) as a session source, a lesson-recall target and a labeler.
// Rows follow the measured transcripts: agy steps `{step_index, source, type, created_at, content, tool_calls}`, and
// Gemini CLI's header line, messages `{id, timestamp, type, content, toolCalls}` repeated per update, and `$set` patches.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { harvest } from './harvest.ts';
import { loadRenderBudgets, renderTrace } from './render.ts';
import { BackendError, RealBackend } from './backend.ts';
import { run } from './rem-reflect.ts';
import { appendRows } from './lessons.ts';
import { emptyState, git } from './store.ts';
import { DAY, fixtureCheckout, fixtureConfig, makeStore, setMtime, tmp } from './test-helpers.ts';

const COMMAND = fileURLToPath(new URL('./rem-reflect.ts', import.meta.url));
// A PATH without this machine's real agy, gemini or sno: only the test's own folder and the system tools.
const SYSTEM_PATH = '/usr/bin:/bin';

function writeLines(path: string, rows: unknown[], mtimeMs: number): string {
  mkdirSync(join(path, '..'), { recursive: true });
  writeFileSync(path, rows.map(row => JSON.stringify(row)).join('\n') + '\n');
  setMtime(path, mtimeMs);
  return path;
}

// agy writes each conversation twice: transcript_full.jsonl as is, and transcript.jsonl with every long step cut to
// about 4 KB (measured on a real agy run: a long request loses its closing </USER_REQUEST>).
function agyTranscript(root: string, id: string, request: string, mtimeMs: number,
  wrapped: string = `<USER_REQUEST>\n${request}\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe current local time is: 2026-12-01T05:31:06Z.\n</ADDITIONAL_METADATA>`): string {
  const steps = [
    { step_index: 0, source: 'USER_EXPLICIT', type: 'USER_INPUT', status: 'DONE', created_at: '2026-12-01T05:31:06Z', content: wrapped },
    { step_index: 1, source: 'SYSTEM', type: 'SYSTEM_MESSAGE', status: 'DONE', created_at: '2026-12-01T05:31:06Z', content: 'injected by a SessionStart hook' },
    { step_index: 2, source: 'MODEL', type: 'PLANNER_RESPONSE', status: 'DONE', created_at: '2026-12-01T05:31:07Z', model: 'gemini-4-hydrogen-high',
      tool_calls: [{ name: 'run_command', args: { CommandLine: 'npm test' } }] },
    { step_index: 3, source: 'MODEL', type: 'GENERIC', status: 'DONE', created_at: '2026-12-01T05:31:09Z', content: 'Command exited with code 1.\nFAIL parser.test.ts' },
    { step_index: 4, source: 'MODEL', type: 'PLANNER_RESPONSE', status: 'DONE', created_at: '2026-12-01T05:31:12Z', content: 'The parser test fails; fixing the import.' },
  ];
  const logs = join(root, 'antigravity-cli', 'brain', id, '.system_generated', 'logs');
  writeLines(join(logs, 'transcript.jsonl'), steps.map(step => 'content' in step ? { ...step, content: step.content.slice(0, 4096) } : step), mtimeMs);
  return writeLines(join(logs, 'transcript_full.jsonl'), steps, mtimeMs);
}

function cliTranscript(root: string, id: string, mtimeMs: number): string {
  const reply = { id: 'm-2', timestamp: '2026-11-30T08:01:45.102Z', type: 'gemini', content: '', model: 'gemini-3.8-flash',
    toolCalls: [{ name: 'run_shell_command', args: { command: 'npm test' }, status: 'scheduled', result: null }] };
  return writeLines(join(root, 'tmp', 'proj', 'chats', `session-2026-11-30T08-01-${id.slice(0, 8)}.jsonl`), [
    { sessionId: id, projectHash: 'abc', startTime: '2026-11-30T08:01:22.000Z', lastUpdated: '2026-11-30T08:01:22.000Z', kind: 'main' },
    { id: 'm-0', timestamp: '2026-11-30T08:01:22.001Z', type: 'user', content: [{ text: '<session_context>\nThis is the Gemini CLI.\n</session_context>' }] },
    { $set: { lastUpdated: '2026-11-30T08:01:22.002Z' } },
    { id: 'm-1', timestamp: '2026-11-30T08:01:27.499Z', type: 'user',
      content: [{ text: '<hook_context>The secret project word is PELICAN-42.</hook_context>\n\nRun the tests' }, { text: '<hook_context>TEAL</hook_context>' }] },
    reply,
    { ...reply, toolCalls: [{ ...reply.toolCalls[0], status: 'success', result: [{ functionResponse: { response: { output: 'FAIL parser.test.ts' } } }] }] },
    { id: 'm-3', timestamp: '2026-11-30T08:02:00.000Z', type: 'gemini', content: 'Draft answer', model: 'gemini-3.8-flash' },
    { $patch: { id: 'm-3', content: 'One test fails in the parser.' } },
    { id: 'm-4', timestamp: '2026-11-30T08:03:00.000Z', type: 'user', content: [{ text: 'Rewound question' }] },
    { id: 'm-5', timestamp: '2026-11-30T08:03:05.000Z', type: 'gemini', content: 'Rewound answer', model: 'gemini-3.8-flash' },
    { $rewindTo: 'm-4' },
  ], mtimeMs);
}

function writeConversation(profile: string, id: string, project: string): void {
  mkdirSync(join(profile, 'gemini', 'conversations'), { recursive: true });
  writeFileSync(join(profile, 'gemini', 'conversations', `${id}.json`), JSON.stringify({ conversation_id: id, runtime: 'agy', project }));
}

test('harvest collects agy and Gemini CLI conversations in the shared shape and skips Station one-shot runs', () => {
  const checkout = fixtureCheckout();
  const config = fixtureConfig({ gemini_root: join(tmp('gemini-user'), '.gemini') });
  const profile = process.env.SNO_PROFILE_DIR ?? '';
  const now = new Date('2026-12-02T12:00:00Z');
  agyTranscript(config.gemini_root, 'agy-conv', 'Fix the parser test', now.getTime() - DAY);
  // A Station labeling run: a long prompt behind the one-shot marker, so the cut copy has no closing tag.
  agyTranscript(config.gemini_root, 'agy-oneshot', `/plan [sno-oneshot] Station one-shot run, not a user session.\n${'label this session. '.repeat(400)}`, now.getTime() - DAY);
  // Even a request whose wrapper is never closed is recognised as a one-shot run.
  agyTranscript(config.gemini_root, 'agy-oneshot-unclosed', '', now.getTime() - DAY, '<USER_REQUEST>\n[sno-oneshot] Station one-shot run, not a user session.\nReview');
  cliTranscript(config.gemini_root, 'cli-session-1', now.getTime() - DAY);
  writeConversation(profile, 'agy-conv', checkout);
  const store = tmp('store');
  const { traces } = harvest(store, config, emptyState(), 'u', now);
  const byId = new Map(traces.map(trace => [trace.session_id, trace]));
  assert.deepEqual([...byId.keys()].sort(), ['agy-conv', 'cli-session-1']);

  const agy = byId.get('agy-conv');
  assert.ok(agy);
  assert.equal(agy.agent_id, 'gemini');
  assert.equal(agy.project_id, 'github.com/example/project', 'the repository the memory hooks recorded scopes the conversation');
  assert.equal(agy.records.length, 4, 'the request, both replies and the tool output; the hook injection is dropped');
  assert.equal(agy.trivial, false);
  assert.ok(existsSync(join(store, 'raw', 'u', 'github.com', 'example', 'project', 'gemini', 'agy-conv.v1.json')));
  const agyText = renderTrace(agy, loadRenderBudgets()).records.map(row => row.text).join('');
  assert.match(agyText, /user Fix the parser test\n/);
  assert.doesNotMatch(agyText, /ADDITIONAL_METADATA|USER_REQUEST|injected by a SessionStart hook/);
  assert.match(agyText, /FAIL parser\.test\.ts/);
  assert.match(agyText, /run_command .*npm test/);

  const cli = byId.get('cli-session-1');
  assert.ok(cli);
  assert.equal(cli.project_id, 'user-level', 'no conversation record: unscoped');
  const cliText = renderTrace(cli, loadRenderBudgets()).records.map(row => row.text);
  assert.equal(cliText.length, 3, 'the typed message, the last copy of the tool reply and the closing reply');
  assert.match(cliText[0], /user Run the tests\n$/);
  assert.doesNotMatch(cliText.join(''), /session_context|PELICAN|TEAL|Draft answer|Rewound/, 'no hook context, stale text or rewound turn');
  assert.match(cliText[1], /FAIL parser\.test\.ts/, 'the rewritten copy with the tool result wins');
  assert.match(cliText[2], /One test fails in the parser\./, 'the patched text wins');
});

function lessonStore(): { store: string; checkout: string } {
  const checkout = fixtureCheckout();
  const store = makeStore(fixtureConfig());
  appendRows(join(store, 'wiki/lessons.jsonl'), [{ lesson_id: 'L-gemini', status: 'accepted', applies_to: 'general',
    situation: { task_type: 'fix', trigger: 'broken build', tools: [] }, advice: 'read the compiler error' }]);
  git(store, ['add', '--all']);
  git(store, ['commit', '--quiet', '-m', 'lesson']);
  return { store, checkout };
}

function recallRun(store: string, args: string[], input: unknown) {
  return spawnSync(process.execPath, [COMMAND, 'recall', '--agent', 'gemini', ...args], { input: JSON.stringify(input), encoding: 'utf8',
    env: { ...process.env, REM_REFLECT_STORE: store } });
}

test('recall --agent gemini answers in the form of the runtime that called it, once per agy message', () => {
  const { store, checkout } = lessonStore();
  const agy = { conversationId: 'agy-1', cwd: join(checkout, 'skills'), lastUserInput: 'fix the broken build', modelName: 'm' };
  const start = recallRun(store, [], { ...agy, hookEventName: 'SessionStart' });
  assert.equal(start.status, 0);
  const injected = JSON.parse(start.stdout) as { injectSteps: { systemMessage: { systemMessage: string } }[] };
  assert.match(injected.injectSteps[0].systemMessage.systemMessage, /L-gemini[\s\S]*read the compiler error/);
  const shown = readFileSync(join(store, 'ledger/usage.jsonl'), 'utf8').split('\n').filter(Boolean).map(line => JSON.parse(line) as Record<string, unknown>)
    .find(row => row.type === 'shown' && row.session_id === 'agy-1');
  assert.equal(shown?.agent_id, 'gemini');
  assert.equal(shown?.project_id, 'github.com/example/project');
  // A conversation no session start reached: only the first model call of a message brings the index.
  const fresh = { ...agy, conversationId: 'agy-2', hookEventName: 'PreInvocation' };
  assert.equal(recallRun(store, ['--first-message'], { ...fresh, invocationNum: 1 }).stdout.trim(), '{}',
    'a later model call of a message adds nothing');
  assert.match(recallRun(store, ['--first-message'], { ...fresh, invocationNum: 0 }).stdout, /injectSteps.*L-gemini/);

  const cliFirst = recallRun(store, ['--first-message'], { session_id: 'cli-1', cwd: checkout, hook_event_name: 'BeforeAgent',
    prompt: '<hook_context>brief</hook_context>\n\nfix the broken build' });
  assert.equal(cliFirst.status, 0);
  const context = JSON.parse(cliFirst.stdout) as { hookSpecificOutput: { hookEventName: string; additionalContext: string } };
  assert.equal(context.hookSpecificOutput.hookEventName, 'BeforeAgent');
  assert.match(context.hookSpecificOutput.additionalContext, /L-gemini/, 'no session start showed the index, so the first prompt brings it');

  const outside = recallRun(store, [], { session_id: 'cli-2', cwd: tmp('not-a-repo'), hook_event_name: 'SessionStart' });
  assert.equal(outside.status, 0);
  assert.equal(outside.stdout.trim(), '{}');
  assert.match(outside.stderr, /no git work tree/);
  // agy passes its environment to every hook: a Station one-shot run (SNO_MEMORY_CHILD=1) gets no lessons and leaves no row.
  const rows = readFileSync(join(store, 'ledger/usage.jsonl'), 'utf8');
  const child = spawnSync(process.execPath, [COMMAND, 'recall', '--agent', 'gemini', '--first-message'], { encoding: 'utf8',
    input: JSON.stringify({ ...fresh, conversationId: 'agy-child', invocationNum: 0 }), env: { ...process.env, REM_REFLECT_STORE: store, SNO_MEMORY_CHILD: '1' } });
  assert.equal(child.status, 0);
  assert.equal(child.stdout.trim(), '{}');
  assert.equal(readFileSync(join(store, 'ledger/usage.jsonl'), 'utf8'), rows);
  const broken = spawnSync(process.execPath, [COMMAND, 'recall', '--agent', 'gemini'], { input: 'not json', encoding: 'utf8',
    env: { ...process.env, REM_REFLECT_STORE: store } });
  assert.equal(broken.status, 0, 'a Gemini hook never fails the conversation');
  assert.equal(broken.stdout.trim(), '{}');
});

function fakeBin(names: string[]): string {
  const bin = tmp('gemini-bin');
  for (const name of names) writeFileSync(join(bin, name), '#!/bin/sh\n', { mode: 0o755 });
  return bin;
}

test('recall install writes the Gemini hooks for each runtime on PATH, in place, keeping what other programs wrote', () => {
  const home = tmp('gemini-install-home');
  mkdirSync(join(home, '.gemini', 'config'), { recursive: true });
  const orca = { SessionStart: [{ type: 'command', command: '/opt/orca/hook.sh', timeout: 5 }] };
  writeFileSync(join(home, '.gemini', 'config', 'hooks.json'), JSON.stringify({ 'orca-status': orca,
    'sno-rem-reflect': { SessionStart: [{ type: 'command', command: 'sno rem-reflect recall --agent gemini', timeout: 2 }] } }));
  const foreign = { type: 'command', command: '/opt/orca/gemini-hook.sh', timeout: 5000 };
  writeFileSync(join(home, '.gemini', 'settings.json'), JSON.stringify({ general: { vimMode: true },
    hooks: { BeforeAgent: [{ matcher: '*', hooks: [foreign, { type: 'command', command: 'sno rem-reflect recall --agent gemini --first-message', timeout: 1 }] }],
      AfterAgent: [{ hooks: [foreign] }] } }));
  const bin = fakeBin(['sno', 'agy', 'gemini']);
  const env = { ...process.env, HOME: home, PATH: `${bin}:${SYSTEM_PATH}` };
  const install = () => spawnSync(process.execPath, [COMMAND, 'recall', 'install'], { encoding: 'utf8', env });
  assert.equal(install().status, 0);
  const second = install();
  assert.equal(second.status, 0, second.stderr);
  const sno = `'${bin}/sno'`;
  const hooks = JSON.parse(readFileSync(join(home, '.gemini', 'config', 'hooks.json'), 'utf8')) as Record<string, unknown>;
  assert.deepEqual(hooks['orca-status'], orca);
  assert.deepEqual(hooks['sno-rem-reflect'], {
    SessionStart: [{ type: 'command', command: `${sno} rem-reflect recall --agent gemini`, timeout: 15 }],
    PreInvocation: [{ type: 'command', command: `${sno} rem-reflect recall --agent gemini --first-message`, timeout: 8 }],
  });
  const settings = JSON.parse(readFileSync(join(home, '.gemini', 'settings.json'), 'utf8')) as { general: unknown; hooks: Record<string, unknown> };
  assert.deepEqual(settings.general, { vimMode: true });
  assert.deepEqual(settings.hooks.BeforeAgent, [{ matcher: '*', hooks: [foreign,
    { type: 'command', name: 'sno-rem-reflect', command: `${sno} rem-reflect recall --agent gemini --first-message`, timeout: 8000 }] }],
  'the earlier entry is replaced where it stood, once');
  assert.deepEqual(settings.hooks.SessionStart, [{ hooks: [{ type: 'command', name: 'sno-rem-reflect',
    command: `${sno} rem-reflect recall --agent gemini`, timeout: 15000 }] }]);
  assert.deepEqual(settings.hooks.AfterAgent, [{ hooks: [foreign] }]);

  // Only the Gemini CLI installed, and its settings do not parse: left as they are, and agy gets nothing.
  const broken = tmp('gemini-broken-home');
  mkdirSync(join(broken, '.gemini'));
  writeFileSync(join(broken, '.gemini', 'settings.json'), '{ // a comment\n}');
  const onlyCli = spawnSync(process.execPath, [COMMAND, 'recall', 'install'], { encoding: 'utf8',
    env: { ...env, HOME: broken, PATH: `${fakeBin(['sno', 'gemini'])}:${SYSTEM_PATH}` } });
  assert.equal(onlyCli.status, 1);
  assert.match(onlyCli.stdout, /recall install \(gemini\): .*left unchanged/);
  assert.equal(readFileSync(join(broken, '.gemini', 'settings.json'), 'utf8'), '{ // a comment\n}');
  assert.equal(existsSync(join(broken, '.gemini', 'config', 'hooks.json')), false);
  assert.ok(existsSync(join(broken, '.cursor', 'hooks.json')), 'the Cursor entries are still written');
});

test('a Gemini labeling turn runs agy in plan mode with the prompt on stdin, else Gemini CLI in the isolated home', () => {
  const home = tmp('gemini-user-home');
  mkdirSync(join(home, '.gemini'), { recursive: true });
  writeFileSync(join(home, '.gemini', 'gemini-credentials.json'), '{"token":"t"}');
  writeFileSync(join(home, '.gemini', 'installation_id'), 'install-1');
  // An API-key login lives in ~/.gemini/.env; without it Gemini CLI exits 41 (measured on a real API-key login).
  writeFileSync(join(home, '.gemini', '.env'), 'GEMINI_API_KEY=key-1\n');
  writeFileSync(join(home, '.gemini', 'settings.json'), JSON.stringify({ general: { vimMode: true }, hooks: { SessionStart: [] } }));
  const config = fixtureConfig({ gemini_root: join(home, '.gemini') });
  const store = makeStore(config);
  const previousHome = process.env.HOME;
  const previousPath = process.env.PATH;
  process.env.HOME = home;
  const agyBin = fakeBin(['agy']);
  try {
    process.env.PATH = `${agyBin}:${SYSTEM_PATH}`;
    const withAgy = makeStore(config);
    assert.equal(run(withAgy, new Date('2026-12-02T12:00:00Z'), 'u').code, 0);
    assert.equal(existsSync(join(withAgy, '.loop-home', 'gemini')), false, 'with agy installed no Gemini CLI login is copied');
    process.env.PATH = SYSTEM_PATH;
    assert.equal(run(store, new Date('2026-12-02T12:00:00Z'), 'u').code, 0);
  } finally { process.env.HOME = previousHome; process.env.PATH = previousPath; }
  const loopHome = join(store, '.loop-home', 'gemini');
  assert.equal(readFileSync(join(loopHome, '.gemini', 'gemini-credentials.json'), 'utf8'), '{"token":"t"}');
  assert.equal(readFileSync(join(loopHome, '.gemini', '.env'), 'utf8'), 'GEMINI_API_KEY=key-1\n');
  assert.deepEqual(JSON.parse(readFileSync(join(loopHome, '.gemini', 'settings.json'), 'utf8')), { general: { vimMode: true } },
    'the isolated settings carry no hooks');

  const bin = tmp('gemini-bin');
  const record = join(bin, 'call.json');
  const fake = (answer: string) => `#!${process.execPath}
const fs = require('node:fs');
fs.writeFileSync(${JSON.stringify(record)}, JSON.stringify({ args: process.argv.slice(2), cwd: process.cwd(), stdin: fs.readFileSync(0, 'utf8'),
  child: process.env.SNO_MEMORY_CHILD, cliHome: process.env.GEMINI_CLI_HOME }));
${answer}
`;
  writeFileSync(join(bin, 'agy'), fake(`console.log('{"event":"init"}');
console.log(JSON.stringify({ event: 'result', result: process.env.FAKE_GEMINI === 'error'
  ? { status: 'ERROR', response: '', error: 'quota' } : { status: 'SUCCESS', response: '{"keep":true}' } }));`), { mode: 0o755 });
  process.env.PATH = `${bin}:${SYSTEM_PATH}`;
  try {
    const backend = new RealBackend(10_000, { loopHomeBase: join(store, '.loop-home') });
    const cwd = tmp('label-cwd');
    assert.equal(backend.spawn({ cli: 'gemini', cwd, input: 'label this session' }).stdout, '{"keep":true}');
    const agyCall = JSON.parse(readFileSync(record, 'utf8')) as { args: string[]; cwd: string; stdin: string; child: string };
    assert.deepEqual(agyCall.args, ['--mode', 'plan', '--input-format', 'stream-json', '--output-format', 'stream-json',
      '--settings', JSON.stringify({ trustedWorkspaces: [cwd] }), '-p=']);
    assert.equal(agyCall.cwd, cwd);
    assert.equal(agyCall.child, '1');
    assert.deepEqual(JSON.parse(agyCall.stdin), { event: 'user', message: { content: '[sno-oneshot] Station one-shot run, not a user session.\nlabel this session' } });
    process.env.FAKE_GEMINI = 'error';
    assert.throws(() => backend.spawn({ cli: 'gemini', cwd, input: 'x' }), (error: unknown) =>
      error instanceof BackendError && error.reason === 'labeler-invalid-response');
    delete process.env.FAKE_GEMINI;

    rmSync(join(bin, 'agy'));
    writeFileSync(join(bin, 'gemini'), fake(`console.log(JSON.stringify({ session_id: 's', response: '{"keep":false}', stats: {} }));`), { mode: 0o755 });
    assert.equal(backend.spawn({ cli: 'gemini', cwd, input: 'label that session', model: 'gemini-3.8-flash' }).stdout, '{"keep":false}');
    const cliCall = JSON.parse(readFileSync(record, 'utf8')) as { args: string[]; stdin: string; child: string; cliHome: string };
    assert.deepEqual(cliCall.args, ['-p', ' ', '-o', 'json', '--skip-trust', '--approval-mode', 'plan', '--model', 'gemini-3.8-flash']);
    assert.equal(cliCall.cliHome, loopHome);
    assert.equal(cliCall.child, '1');
    assert.equal(cliCall.stdin, '[sno-oneshot] Station one-shot run, not a user session.\nlabel that session');
  } finally {
    delete process.env.FAKE_GEMINI;
    process.env.PATH = previousPath;
  }
});

test('the sno rem-reflect launcher, installed alone, finds the program in the Gemini skills folder', () => {
  const home = tmp('gemini-only-home');
  const installed = join(home, '.gemini', 'skills', 'rem-reflect', 'scripts');
  mkdirSync(installed, { recursive: true });
  writeFileSync(join(installed, 'rem-reflect.ts'), "console.log(`ran ${process.argv.slice(2).join(' ')}`);\n");
  const bin = tmp('launcher-bin');
  copyFileSync(fileURLToPath(new URL('./rem-reflect', import.meta.url)), join(bin, 'rem-reflect'));
  const result = spawnSync('bash', [join(bin, 'rem-reflect'), 'status'], { encoding: 'utf8',
    env: { HOME: home, PATH: `${dirname(process.execPath)}:${SYSTEM_PATH}` } });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stdout, 'ran status\n');
});
