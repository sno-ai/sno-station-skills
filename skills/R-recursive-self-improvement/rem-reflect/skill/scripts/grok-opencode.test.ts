import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { RealBackend } from './backend.ts';
import { readCalls } from './calls.ts';
import { harvest } from './harvest.ts';
import { loadRenderBudgets, renderTrace } from './render.ts';
import { emptyState, git } from './store.ts';
import { appendRows } from './lessons.ts';
import { DAY, fixtureCheckout, fixtureConfig, makeStore, setMtime, tmp } from './test-helpers.ts';

test('harvest reads Grok and OpenCode conversations and skips internal runs', () => {
  const grok_root = tmp('grok-home');
  const opencode_root = tmp('opencode-data');
  const config = Object.assign(fixtureConfig(), { grok_root, opencode_root });
  const now = new Date('2026-12-10T12:00:00Z');
  const at = now.getTime() - DAY;
  for (const [id, prompt] of [['grok-normal', 'Fix the Grok parser'], ['grok-review', '[sno-oneshot] Review the parser']]) {
    const path = join(grok_root, 'agent-host', 'projects', 'fixture', 'agent-transcripts', id, id + '.jsonl');
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, [
      { role: 'user', message: { content: [{ type: 'text', text: '<timestamp>2026-12-09</timestamp>\n<user_query>\n' + prompt + '\n</user_query>' }] } },
      { role: 'assistant', message: { content: [{ type: 'text', text: 'Grok parser repaired' }] } },
    ].map(row => JSON.stringify(row)).join('\n') + '\n');
    setMtime(path, at);
  }
  execFileSync('python3', ['-c', `
import json, sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.executescript("""
      CREATE TABLE session_v2 (id TEXT PRIMARY KEY, directory TEXT);
      CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER, time_created INTEGER, time_updated INTEGER, data TEXT);
      CREATE TABLE session_part (message_id TEXT, session_id TEXT, ordinal INTEGER, type TEXT, call_id TEXT, data TEXT);
    """)
    at = int(sys.argv[2])
    for session, prompt in [('ses_normal', 'Fix the OpenCode parser'), ('ses_review', '[sno-oneshot] Review the parser')]:
        db.execute('INSERT INTO session_v2 VALUES (?, ?)', (session, ''))
        db.execute('INSERT INTO session_message VALUES (?, ?, ?, ?, ?, ?, ?)', (session+'u', session, 'user', 4, at, at, json.dumps({'text': prompt})))
        db.execute('INSERT INTO session_message VALUES (?, ?, ?, ?, ?, ?, ?)', (session+'a', session, 'assistant', 7, at, at, '{}'))
        db.execute('INSERT INTO session_part VALUES (?, ?, ?, ?, ?, ?)', (session+'a', session, 0, 'text', None, '{"text":"OpenCode parser repaired"}'))
        for ordinal, state in enumerate([
            {'status': 'completed', 'input': {'command': 'make test'}, 'metadata': {},
             'content': [{'type': 'text', 'text': 'Parser test failed'}, {'type': 'text', 'text': 'Expected two imports'}]},
            {'status': 'error', 'input': {'command': 'make lint'},
             'error': {'type': 'tool.execution', 'message': 'Could not start lint'}},
            {'status': 'error', 'input': {'command': 'make format'}, 'error': 'Could not start format'},
        ], 1):
            part = {'id': f'call_{ordinal}', 'name': 'bash', 'state': state}
            db.execute('INSERT INTO session_part VALUES (?, ?, ?, ?, ?, ?)', (session+'a', session, ordinal, 'tool', part['id'], json.dumps(part)))
`, join(opencode_root, 'opencode.db'), String(at)]);
  const { traces } = harvest(tmp('grok-opencode-store'), config, emptyState(), 'u', now);
  assert.deepEqual(traces.map(trace => [trace.agent_id, trace.session_id]).sort(), [['grok', 'grok-normal'], ['opencode', 'ses_normal']]);
  const rendered = traces.flatMap(trace => renderTrace(trace, loadRenderBudgets()).records.map(record => record.text)).join('');
  assert.match(rendered, /user Fix the Grok parser/);
  assert.match(rendered, /assistant Grok parser repaired/);
  assert.match(rendered, /user Fix the OpenCode parser/);
  assert.match(rendered, /assistant OpenCode parser repaired/);
  assert.ok(rendered.includes('tool_result Parser test failed\\nExpected two imports'), rendered);
  assert.deepEqual(traces.filter(trace => trace.agent_id === 'opencode').flatMap(readCalls)
    .filter(call => call.failed).map(call => call.error_excerpt), ['Could not start lint', 'Could not start format']);
  assert.ok(rendered.includes('tool_result Could not start lint'), rendered);
});

test('the native labelers read marked input and OpenCode uses the original data directory', async (t) => {
  const bin = tmp('grok-opencode-bin');
  const isolated = tmp('grok-opencode-labelers');
  const home = tmp('grok-opencode-user');
  const config = join(home, '.config');
  const prior = { HOME: process.env.HOME, PATH: process.env.PATH, GROK_HOME: process.env.GROK_HOME,
    XDG_DATA_HOME: process.env.XDG_DATA_HOME, XDG_CONFIG_HOME: process.env.XDG_CONFIG_HOME,
    OPENCODE_CONFIG_DIR: process.env.OPENCODE_CONFIG_DIR };
  t.after(() => {
    for (const [key, value] of Object.entries(prior)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  });
  Object.assign(process.env, { HOME: home, GROK_HOME: join(home, '.grok'), XDG_DATA_HOME: join(home, 'data'),
    XDG_CONFIG_HOME: config, OPENCODE_CONFIG_DIR: join(config, 'opencode'), PATH: `${bin}:${prior.PATH}` });
  mkdirSync(join(config, 'opencode'), { recursive: true });
  mkdirSync(join(home, 'data', 'opencode'), { recursive: true });
  execFileSync('python3', ['-c', `
import json, sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.executescript('''
      CREATE TABLE session_v2 (id TEXT PRIMARY KEY, agent TEXT, model TEXT, time_updated INTEGER);
      CREATE TABLE session_message (session_id TEXT, type TEXT, seq INTEGER, data TEXT);
      INSERT INTO session_message VALUES ('marked', 'user', 1, '{"text":"[sno-oneshot] Label another session"}');
    ''')
    db.executemany('INSERT INTO session_v2 VALUES (?, ?, ?, ?)', [
        (session, agent, json.dumps({'providerID': 'acme', 'id': model}), updated)
        for session, agent, model, updated in [('mine', None, 'mine-1', 1000),
            ('marked', 'build', 'reviewer-2', 2000), ('review', 'sno-review', 'reviewer-1', 3000)]
    ])
`, join(home, 'data', 'opencode', 'opencode.db')]);
  writeFileSync(join(bin, 'grok'), `#!/usr/bin/env node
const fs = require('node:fs');
const args = process.argv.slice(2);
if (process.env.HOME === ${JSON.stringify(home)} || !args.includes('--no-memory')
    || args[args.indexOf('--permission-mode') + 1] !== 'plan'
    || !fs.readFileSync(args[args.indexOf('--prompt-file') + 1], 'utf8').startsWith('[sno-oneshot]')) process.exit(3);
console.log('{"text":"Grok verdict"}');
`, { mode: 0o700 });
  writeFileSync(join(bin, 'opencode'), `#!/usr/bin/env node
const fs = require('node:fs');
const { join } = require('node:path');
const args = process.argv.slice(2);
const config = JSON.parse(process.env.OPENCODE_CONFIG_CONTENT);
const configDir = process.env.OPENCODE_CONFIG_DIR || join(process.env.XDG_CONFIG_HOME || join(process.env.HOME, '.config'), 'opencode');
if (!process.env.HOME.startsWith(${JSON.stringify(`${isolated}/`)})
    || !configDir.startsWith(process.env.HOME + '/')
    || process.env.XDG_DATA_HOME !== ${JSON.stringify(join(home, 'data'))}
    || !fs.existsSync(join(process.env.XDG_DATA_HOME, 'opencode', 'opencode.db'))
    || fs.readdirSync('.').length !== 0 || !args.includes('--standalone')
    || !args.includes('--archived') || 'plugin' in config
    || config.agents['sno-review'].permissions[0].effect !== 'deny'
    || !fs.readFileSync(0, 'utf8').startsWith('[sno-oneshot]')) process.exit(3);
const settings = JSON.stringify([config.provider?.acme?.name, config.model]);
console.log(JSON.stringify({ type: 'text', part: { text: 'OpenCode verdict from ' + args[args.indexOf('-m') + 1] + ' ' + settings } }));
`, { mode: 0o700 });
  const backend = new RealBackend(5_000, { loopHomeBase: isolated });
  assert.equal(backend.spawn({ cli: 'grok', cwd: home, input: 'Label the session' }).stdout, 'Grok verdict');
  const label = () => backend.spawn({ cli: 'opencode', cwd: home, input: 'Label the session' }).stdout;
  await t.test('labels without a config file', (t) => {
    const log = t.mock.method(console, 'error', () => {});
    assert.equal(label(), 'OpenCode verdict from acme/mine-1 [null,null]');
    assert.deepEqual(log.mock.calls.map(call => call.arguments), []);
  });
  for (const file of ['opencode.json', 'opencode.jsonc']) {
    await t.test('reads comments and trailing commas in ' + file, () => {
      const path = join(config, 'opencode', file);
      try {
        writeFileSync(path, `{
  // Keep comment markers and commas inside strings.
  "provider": {"acme":{"name":"Fixture // /* provider, } */",},},
  /* A block comment */
  "model": "acme/default",
  "plugin": ["fixture-plugin",],
}`);
        assert.equal(label(), 'OpenCode verdict from acme/mine-1 ["Fixture // /* provider, } */","acme/default"]');
      } finally {
        rmSync(path);
      }
    });
  }
  await t.test('warns and labels with malformed settings', (t) => {
    const log = t.mock.method(console, 'error', () => {});
    writeFileSync(join(config, 'opencode', 'opencode.json'), '{');
    assert.equal(label(), 'OpenCode verdict from acme/mine-1 [null,null]');
    assert.deepEqual(log.mock.calls.map(call => call.arguments), [
      ['opencode: could not read opencode.json; continuing without copied settings'],
    ]);
  });
});

test('recall and lesson accept both agents and write usage against the right session', () => {
  const checkout = fixtureCheckout();
  const store = makeStore(fixtureConfig());
  appendRows(join(store, 'wiki', 'lessons.jsonl'), [{ lesson_id: 'L-native-agents', status: 'accepted', applies_to: 'general',
    situation: { task_type: 'fix', trigger: 'broken parser', tools: [] }, advice: 'Read the parser error' }]);
  git(store, ['add', '--all']);
  git(store, ['commit', '--quiet', '-m', 'accepted lesson']);
  const cli = fileURLToPath(new URL('./rem-reflect.ts', import.meta.url));
  for (const [agent, variable, session] of [['grok', 'GROK_SESSION_ID', 'grok-lesson'], ['opencode', 'OPENCODE_SESSION_ID', 'ses_lesson']]) {
    const options = { cwd: checkout, encoding: 'utf8' as const, input: '',
      env: { ...process.env, HOME: tmp('recall-home'), REM_REFLECT_STORE: store, [variable]: session } };
    const recall = spawnSync(process.execPath, [cli, 'recall', '--agent', agent], options);
    assert.equal(recall.status, 0, recall.stderr);
    assert.match(recall.stdout, /L-native-agents.*Read the parser error/);
    const detail = spawnSync(process.execPath, [cli, 'lesson', 'L-native-agents', '--agent', agent, '--cwd', checkout], options);
    assert.equal(detail.status, 0, detail.stderr);
    assert.match(detail.stdout, /Read the parser error/);
  }
  const rows = readFileSync(join(store, 'ledger', 'usage.jsonl'), 'utf8').trim().split('\n').map(line => JSON.parse(line));
  assert.deepEqual(rows.filter(row => row.type === 'shown').map(row => [row.agent_id, row.session_id]),
    [['grok', 'grok-lesson'], ['opencode', 'ses_lesson']]);
});
