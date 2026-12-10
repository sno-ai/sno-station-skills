import { execFileSync, spawnSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import type { SpawnSyncOptionsWithStringEncoding } from 'node:child_process';
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';
import { defaultConfig, isObject } from './config.ts';
import type { Config } from './config.ts';
import { message } from './text.ts';
import type { Harness } from './identity.ts';
import { CeilingReached, ceilings } from './session.ts';
import { onPath } from './gemini.ts';

export type Cli = 'claude' | 'codex' | 'hermes' | 'openclaw' | 'cursor' | 'gemini' | 'grok' | 'opencode';
// `kind` records the call role without inferring it from the prompt shape.
export interface SpawnRequest { cli: Cli; model?: string; provider?: string; cwd: string; input: string; kind?: 'labeler' | 'model' | 'preflight' }
export interface Backend {
  spawn(request: SpawnRequest): { stdout: string };
  // A trivial health check of the CLI (optionally under a model). True when the CLI answered.
  preflight?(cli: Cli, cwd: string, model?: string): boolean;
}
export class BackendError extends Error {
  reason: 'labeler-timeout' | 'labeler-unavailable' | 'labeler-invalid-response';
  // `detail` (a spawn error code, or the exit status and a stderr head) goes into the message only, so
  // a log line explains the failure while `reason` stays the exact token labels and filters match on.
  constructor(reason: BackendError['reason'], detail?: string) { super(detail ? `${reason} (${detail})` : reason); this.reason = reason; }
}
export function otherCli(half: Harness): Cli { return half === 'claude-code' ? 'codex' : 'claude'; }

// Kill a child's whole process group so no grandchild outlives the run. A detached child is
// its own group leader, so its pgid equals its pid; -pid signals every member still alive.
function killGroup(pid: number | undefined): void {
  if (!pid) return;
  try { process.kill(-pid, 'SIGKILL'); } catch { /* the group is already gone */ }
}

// Cursor and Gemini CLI reuse their isolated homes. Grok and OpenCode isolate config per call.
export function seedLoopHomes(store: string, config: Config, log: string[]): void {
  if (existsSync(config.cursor_root)) seedCursorHome(join(store, '.loop-home', 'cursor'), log);
  // Only when the run will use Gemini CLI: with agy installed the copied login would never be used.
  if (existsSync(config.gemini_root) && !onPath('agy')) seedGeminiHome(config.gemini_root, join(store, '.loop-home', 'gemini', '.gemini'), log);
}

// The build contract's isolated Gemini CLI home (GEMINI_CLI_HOME), measured to answer: copies of the login files (a
// Google login, or an API key in .env) and the settings without their hooks, so none of the user's Gemini CLI hooks
// fire and no transcript lands in ~/.gemini.
function seedGeminiHome(source: string, target: string, log: string[]): void {
  mkdirSync(target, { recursive: true, mode: 0o700 });
  for (const name of ['gemini-credentials.json', 'google_accounts.json', 'installation_id', '.env']) {
    if (!existsSync(join(source, name))) { rmSync(join(target, name), { force: true }); continue; }
    copyFileSync(join(source, name), join(target, name));
    chmodSync(join(target, name), 0o600);
  }
  if (!existsSync(join(source, 'gemini-credentials.json')) && !existsSync(join(source, '.env'))) log.push(message('credentialMissing', { cli: 'gemini', path: join(source, 'gemini-credentials.json') }));
  const userSettings = join(source, 'settings.json');
  const isolatedSettings = join(target, 'settings.json');
  let settings: unknown = {};
  try { settings = existsSync(userSettings) ? JSON.parse(readFileSync(userSettings, 'utf8')) : {}; }
  catch (error) { log.push(`gemini settings ${userSettings} unreadable: ${String(error)}; the isolated home has none`); }
  const { hooks: _hooks, ...rest } = isObject(settings) ? settings : {};
  writeFileSync(isolatedSettings, `${JSON.stringify(rest)}\n`, { mode: 0o600 });
}

// The build contract's isolated Cursor home, measured to fire none of the user's Cursor hooks and to keep the run's
// transcript out of the real ~/.cursor: the login (a copy of ~/.config/cursor/auth.json on Linux, a link to the login
// keychains on macOS) and a link to ~/.local/share, where cursor-agent is installed.
function seedCursorHome(target: string, log: string[]): void {
  const home = homedir();
  const links = ['.local/share', ...(process.platform === 'darwin' ? ['Library/Keychains'] : [])];
  for (const part of links) {
    mkdirSync(dirname(join(target, part)), { recursive: true, mode: 0o700 });
    rmSync(join(target, part), { force: true });
    symlinkSync(join(home, part), join(target, part));
  }
  if (process.platform === 'darwin') return;
  const source = join(home, '.config', 'cursor', 'auth.json');
  const login = join(target, '.config', 'cursor', 'auth.json');
  if (!existsSync(source)) { rmSync(login, { force: true }); log.push(message('credentialMissing', { cli: 'cursor', path: source })); return; }
  mkdirSync(dirname(login), { recursive: true, mode: 0o700 });
  copyFileSync(source, login);
  chmodSync(login, 0o600);
}

// The real CLI backend. Each call runs in its own process group with a per-call deadline;
// on timeout the group is killed and a `per-call-timeout` ceiling is thrown so the run stops with no
// child left behind. Each turn uses the owner's own login in place: a copied login that renews invalidates
// the original, so the loop never copies one.
export class RealBackend implements Backend {
  private readonly perCallMs: number;
  private readonly loopHomeBase: string | undefined;
  constructor(perCallMs: number = ceilings.perCallMs, options: { loopHomeBase?: string } = {}) {
    this.perCallMs = perCallMs;
    this.loopHomeBase = options.loopHomeBase;
  }
  // A trivial health check: a one-word prompt under a short deadline. The CLI is healthy when the
  // CLI exits zero; a timeout or non-zero exit is a failed preflight.
  preflight(cli: Cli, cwd: string, model?: string): boolean {
    try { this.spawn({ cli, model, cwd, input: 'reply with ok', kind: 'preflight' }); return true; }
    catch (error) { if (error instanceof CeilingReached) throw error; return false; }
  }
  // Keeps the owner's interactive setup out of a turn and saves no session for the next night to harvest.
  // Claude loads no user, project or local settings (hooks, plugins, output style, model pin; the turn's working
  // directory has no local settings) and no MCP server. Codex loads no config.toml (hook trust, MCP, model pin),
  // so no hook runs.
  isolation(cli: Cli): string[] {
    return cli === 'claude'
      ? ['--setting-sources', 'local', '--strict-mcp-config', '--no-session-persistence']
      : ['--ignore-user-config', '--ephemeral'];
  }
  // The prompt goes to the CLI on stdin, never as an argument: a reading-phase prompt bundles several
  // traces and pages (hundreds of KB) and one argv element is capped at 128 KB on Linux (E2BIG).
  // `claude -p` with no positional prompt reads stdin; `codex exec -` reads stdin.
  spawn({ cli, model, provider, cwd, input }: SpawnRequest): { stdout: string } {
    if (cli === 'gemini') return this.spawnGemini(model, cwd, input);
    if (cli === 'grok' || cli === 'opencode') return this.spawnIsolated(cli, model, input);
    const stationAgent = cli === 'hermes' || cli === 'openclaw';
    if (stationAgent) input = `[sno-oneshot] Station one-shot run, not a user session.\n${input}`;
    const args = cli === 'claude' ? ['-p', '--output-format', 'text', '--allowedTools', 'Read,Grep,Glob', ...this.isolation(cli)]
      : cli === 'codex' ? ['exec', '--skip-git-repo-check', ...this.isolation(cli), '-']
        : cli === 'hermes' ? ['chat', '--query-file', '-', '--oneshot', '-Q', '--ignore-user-config', '--ignore-rules']
          : cli === 'cursor' ? ['-p', '--trust', '--mode', 'ask', '--output-format', 'json']
            : ['agent', '--agent', 'main', '--session-id', `sno-oneshot-${randomUUID()}`, '-m', input, '--json'];
    if (model) args.push(cli === 'hermes' ? '-m' : '--model', model);
    if (cli === 'hermes' && provider) args.push('--provider', provider);
    const options = {
      cwd, env: cli === 'cursor' && this.loopHomeBase ? { ...process.env, HOME: join(this.loopHomeBase, 'cursor') } : undefined, encoding: 'utf8', input,
      timeout: stationAgent ? Math.min(this.perCallMs, 280_000) : this.perCallMs, killSignal: 'SIGKILL', detached: true,
      stdio: ['pipe', 'pipe', 'pipe'], maxBuffer: 64 * 1024 * 1024,
    } satisfies SpawnSyncOptionsWithStringEncoding & { detached: boolean };
    const child = spawnSync(cli === 'cursor' ? 'cursor-agent' : cli, args, options);
    // cursor-agent leaves a language server running after it exits (observed); its group goes with it.
    if (cli === 'cursor') killGroup(child.pid);
    if (child.error) {
      if (isObject(child.error) && child.error.code === 'ETIMEDOUT') { killGroup(child.pid); throw new CeilingReached('per-call-timeout'); }
      throw new BackendError('labeler-unavailable', isObject(child.error) && typeof child.error.code === 'string' ? child.error.code : String(child.error));
    }
    // A non-zero exit is a failed CLI, not usable output: a CLI that is not logged in exits non-zero
    // ("Not logged in" for Claude, HTTP 401 for Codex), which must fail preflight so its harness degrades.
    if (child.status !== 0) {
      // Over SSH on macOS the Cursor CLI cannot open the login keychain; that is a login failure, not a model failure.
      const detail = cli === 'cursor' && /keychain is locked/.test(`${child.stderr}${child.stdout}`) ? 'Cursor CLI login unreadable (keychain locked)'
        : `exit ${child.status}: ${(child.stderr ?? '').trim().split('\n')[0].slice(0, 200)}`;
      throw new BackendError('labeler-unavailable', detail);
    }
    if (cli === 'cursor') {
      let answer: unknown;
      try { answer = JSON.parse(child.stdout); } catch { throw new BackendError('labeler-invalid-response', 'cursor-agent: output is not JSON'); }
      if (!isObject(answer) || answer.is_error === true || typeof answer.result !== 'string') {
        throw new BackendError('labeler-invalid-response', 'cursor-agent: no successful result');
      }
      return { stdout: answer.result };
    }
    if (cli !== 'openclaw') return { stdout: child.stdout ?? '' };
    let answer: unknown;
    try { answer = JSON.parse(child.stdout); }
    catch { throw new BackendError('labeler-invalid-response', 'openclaw: invalid JSON'); }
    if (!isObject(answer) || answer.status !== 'ok' || !isObject(answer.result) || !Array.isArray(answer.result.payloads)) {
      throw new BackendError('labeler-invalid-response', 'openclaw: no successful result.payloads');
    }
    const parts = answer.result.payloads.filter(isObject);
    if (parts.some(part => part.isError === true)) throw new BackendError('labeler-unavailable', 'openclaw: error payload');
    const stdout = parts.map(part => typeof part.text === 'string' ? part.text : '').filter(Boolean).join('\n');
    if (!stdout) throw new BackendError('labeler-invalid-response', 'openclaw: empty answer');
    return { stdout };
  }
  private spawnIsolated(cli: 'grok' | 'opencode', model: string | undefined, prompt: string): { stdout: string } {
    if (!this.loopHomeBase) throw new BackendError('labeler-unavailable', `${cli}: isolated home required`);
    mkdirSync(this.loopHomeBase, { recursive: true, mode: 0o700 });
    const home = mkdtempSync(join(this.loopHomeBase, `${cli}-`));
    try {
      return isolatedTurn(cli, model, prompt, home, this.perCallMs);
    } finally { rmSync(home, { recursive: true, force: true }); }
  }
  // Gemini, read-only plan mode, prompt on stdin, both runtimes marked so our hooks and the next harvest skip the run.
  // agy (preferred when installed) has no isolated home: it reads stdin only as stream-json and keeps the run in the
  // real ~/.gemini; Gemini CLI runs in the isolated home seeded above.
  private spawnGemini(model: string | undefined, cwd: string, prompt: string): { stdout: string } {
    const agy = onPath('agy');
    const marked = `[sno-oneshot] Station one-shot run, not a user session.\n${prompt}`;
    const args = agy ? ['--mode', 'plan', '--input-format', 'stream-json', '--output-format', 'stream-json',
      '--settings', JSON.stringify({ trustedWorkspaces: [cwd] }), '-p=']
      : ['-p', ' ', '-o', 'json', '--skip-trust', '--approval-mode', 'plan'];
    if (model) args.push('--model', model);
    const env: NodeJS.ProcessEnv = { ...process.env, SNO_MEMORY_CHILD: '1',
      ...(!agy && this.loopHomeBase ? { GEMINI_CLI_HOME: join(this.loopHomeBase, 'gemini') } : {}) };
    const options = { cwd, env, encoding: 'utf8', timeout: this.perCallMs, killSignal: 'SIGKILL', detached: true,
      stdio: ['pipe', 'pipe', 'pipe'], maxBuffer: 64 * 1024 * 1024,
      input: agy ? `${JSON.stringify({ event: 'user', message: { content: marked } })}\n` : marked,
    } satisfies SpawnSyncOptionsWithStringEncoding & { detached: boolean };
    const child = spawnSync(agy ? 'agy' : 'gemini', args, options);
    killGroup(child.pid);
    if (child.error) {
      if (isObject(child.error) && child.error.code === 'ETIMEDOUT') throw new CeilingReached('per-call-timeout');
      throw new BackendError('labeler-unavailable', isObject(child.error) && typeof child.error.code === 'string' ? child.error.code : String(child.error));
    }
    if (child.status !== 0) throw new BackendError('labeler-unavailable', `exit ${child.status}: ${(child.stderr ?? '').trim().split('\n')[0].slice(0, 200)}`);
    let answer: unknown;
    try { answer = JSON.parse(agy ? child.stdout.trim().split('\n').at(-1) ?? '' : child.stdout); }
    catch { throw new BackendError('labeler-invalid-response', `${agy ? 'agy' : 'gemini'}: output is not JSON`); }
    const result = agy && isObject(answer) && answer.event === 'result' && isObject(answer.result) && answer.result.status === 'SUCCESS' ? answer.result : !agy ? answer : undefined;
    if (!isObject(result) || typeof result.response !== 'string') throw new BackendError('labeler-invalid-response', `${agy ? 'agy' : 'gemini'}: no successful response`);
    return { stdout: result.response };
  }
}

function isolatedTurn(cli: 'grok' | 'opencode', model: string | undefined, prompt: string, home: string, timeout: number): { stdout: string } {
  const cwd = join(home, 'work');
  mkdirSync(cwd);
  const input = `[sno-oneshot] Station one-shot run, not a user session.\n${prompt}`;
  const { grok_root, opencode_root } = defaultConfig();
  const env = { PATH: process.env.PATH, HOME: home, SNO_MEMORY_CHILD: '1' };
  let args: string[];
  if (cli === 'grok') {
    const target = join(home, '.grok');
    mkdirSync(target, { mode: 0o700 });
    for (const name of ['auth.json', 'config.toml']) {
      const source = join(grok_root, name);
      if (existsSync(source)) copyFileSync(source, join(target, name));
    }
    const promptFile = join(home, 'prompt');
    writeFileSync(promptFile, input, { mode: 0o600 });
    args = ['--prompt-file', promptFile, '--output-format', 'json', '--permission-mode', 'plan', '--no-memory'];
    if (model) args.push('--model', model);
  } else {
    const database = join(opencode_root, 'opencode.db');
    if (!model && existsSync(database)) {
      model = execFileSync('python3', ['-c', `
import json, pathlib, sqlite3, sys
with sqlite3.connect(pathlib.Path(sys.argv[1]).resolve().as_uri() + '?mode=ro', uri=True) as source:
    row = source.execute("""SELECT model FROM session_v2 AS s
        WHERE model IS NOT NULL AND agent IS NOT 'sno-review'
        AND COALESCE((SELECT json_extract(m.data, '$.text') FROM session_message AS m
            WHERE m.session_id = s.id AND m.type = 'user' ORDER BY m.seq LIMIT 1), '') NOT GLOB '[[]sno-oneshot]*'
        ORDER BY time_updated DESC LIMIT 1""").fetchone()
    if row:
        model = json.loads(row[0])
        print(model['providerID'] + '/' + model['id'])
`, database], { encoding: 'utf8', timeout: Math.min(timeout, 20_000) }).trim();
    }
    if (!model) throw new BackendError('labeler-unavailable', 'opencode: no model in session data');
    const configDir = join(process.env.XDG_CONFIG_HOME ?? join(homedir(), '.config'), 'opencode');
    const configName = existsSync(join(configDir, 'opencode.jsonc')) ? 'opencode.jsonc' : 'opencode.json';
    const configPath = join(configDir, configName);
    let config: unknown;
    if (existsSync(configPath)) {
      try {
        // Skip comments and trailing commas, preserving quoted strings in both passes.
        const withoutComments = readFileSync(configPath, 'utf8')
          .replace(/"(?:[^"\\]|\\.)*"|\/\/[^\r\n]*|\/\*[\s\S]*?\*\//g, match => match.startsWith('"') ? match : '');
        const withoutTrailingCommas = withoutComments
          .replace(/"(?:[^"\\]|\\.)*"|,(?=\s*[}\]])/g, match => match === ',' ? '' : match);
        config = JSON.parse(withoutTrailingCommas);
      } catch {
        console.error(`opencode: could not read ${configName}; continuing without copied settings`);
      }
    }
    const { provider, model: defaultModel } = isObject(config) ? config : {};
    Object.assign(env, { XDG_DATA_HOME: dirname(opencode_root),
      OPENCODE_CONFIG_CONTENT: JSON.stringify({ provider, model: defaultModel, agents: { 'sno-review': {
        mode: 'primary', permissions: [{ action: '*', resource: '*', effect: 'deny' }],
      } } }) });
    args = ['run', '--standalone', '--archived', '--format', 'json', '-m', model, '--agent', 'sno-review'];
  }
  const options = { cwd, env, input, encoding: 'utf8', timeout, killSignal: 'SIGKILL',
    detached: true, maxBuffer: 64 * 1024 * 1024 } satisfies SpawnSyncOptionsWithStringEncoding & { detached: boolean };
  const child = spawnSync(cli, args, options);
  killGroup(child.pid);
  if (isObject(child.error) && child.error.code === 'ETIMEDOUT') throw new CeilingReached('per-call-timeout');
  if (child.error || child.status !== 0) throw new BackendError('labeler-unavailable', `${cli}: ${child.error ?? `exit ${child.status}`}`);
  let stdout: string;
  try {
    const events: unknown[] = cli === 'grok' ? [JSON.parse(child.stdout)] : child.stdout.trim().split('\n').map(line => JSON.parse(line));
    stdout = events.filter(isObject).flatMap(event => {
      if (cli === 'grok') return typeof event.text === 'string' ? [event.text] : [];
      return event.type === 'text' && isObject(event.part) && typeof event.part.text === 'string' ? [event.part.text] : [];
    }).join('\n');
  } catch { throw new BackendError('labeler-invalid-response', `${cli}: output is not JSON`); }
  if (!stdout.trim()) throw new BackendError('labeler-invalid-response', `${cli}: empty answer`);
  return { stdout };
}
