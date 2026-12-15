import { existsSync, readFileSync, realpathSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, isAbsolute, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

export interface Config {
  claude_home: string;
  codex_home: string;
  hermes_home: string;
  openclaw_home: string;
  claude_root: string;
  codex_root: string;
  cursor_root: string;
  gemini_root: string;
  grok_root: string;
  opencode_root: string;
  project_names: Record<string, string>;
  time_zone: string;
}

export const paths = {
  identity: join(homedir(), '.sno', 'identity.json'),
  references: fileURLToPath(new URL('../references/', import.meta.url)),
};
// `cloudWaitMs`: how long one nightly upload waits for the cloud's answer, so a stalled cloud cannot hold
// the run silently for as long as the scheduler allows.
// `localSessionsPerHalf`: how many sessions per harness the Local First nightly run asks its own CLI about;
// one agent call each, so a night with hundreds of eligible sessions cannot run for hours.
export const limits = { firstDays: 7, quietMinutes: 30, chunkCharacters: 40_000, cloudWaitMs: 6 * 3_600_000, localSessionsPerHalf: 3 };
export const readingLimits = { ledgerRows: 200 };
export const sizeCaps = { skillMdLines: 30, descriptionChars: 200, reminderLines: 12 };
export const reflectionFiles = {
  raw: 'raw', staging: 'staging', pages: 'wiki/patterns', index: 'wiki/index.md', logs: 'wiki/logs.md',
  lessons: 'wiki/lessons.jsonl', usage: 'ledger/usage.jsonl', ledger: 'ledger/skill-impact.jsonl',
  labelerInput: 'labeler-input.json', labelerOutput: 'labeler-output.json',
  proposal: 'proposal.json', skillMd: 'SKILL.md', patch: 'patch.json', purpose: 'PURPOSE.md',
  report: 'REPORT.md', runLog: 'run.log', localWriter: 'ledger/local-writer.jsonl',
};
export const commands = ['run', 'accept', 'reject', 'tbd', 'recall', 'lesson', 'status', 'install-hooks'];
export const messages = {
  later: 'command not implemented',
  redacted: '[REDACTED]',
  help: `Usage: sno rem-reflect [command]
  run [--now <timestamp>] [--trigger timer|manual]
  accept <proposal-id|lesson-id>
  accept <lesson-id> (--all-projects | --this-project)
  reject <proposal-id|lesson-id>
  tbd <proposal-id|lesson-id>
  recall --agent claude-code|codex|hermes|openclaw|grok|opencode [--first-message] [--session <id>] [--cwd <dir>]
  recall --agent cursor|gemini [--first-message]
  recall install
  lesson <lesson-id> [--session <id>] --agent claude-code|codex|hermes|openclaw|cursor|gemini|grok|opencode --cwd <dir>
  status
  install-hooks --print`,
};

export function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

export function storePath(env: NodeJS.ProcessEnv = process.env): string {
  return resolve(env.REM_REFLECT_STORE ?? join(homedir(), '.sno', 'experience'));
}

export type StationCell = 'off' | 'host' | 'sno-gpu';
export type StationMode = 'local-first' | 'agent-native' | 'rem-enhanced';
export class SettingsUnavailable extends Error {}

// Read the setup-owned settings on every call, with no default for a missing mode.
export function readStationSettings(env: NodeJS.ProcessEnv = process.env): Record<string, unknown> & { mode: StationMode } {
  const path = join(env.SNO_PROFILE_DIR ?? join(homedir(), '.sno'), 'settings.json');
  const fail = (reason: string): never => { throw new SettingsUnavailable(`settings unavailable: ${path}: ${reason}; run sno setup`); };
  if (!existsSync(path)) return fail('file missing');
  let settings: unknown;
  try { settings = JSON.parse(readFileSync(path, 'utf8')); } catch { return fail('not valid JSON'); }
  const file = isObject(settings) ? settings : {};
  const mode = file.mode;
  if (mode !== 'local-first' && mode !== 'agent-native' && mode !== 'rem-enhanced') return fail('mode is missing or unknown');
  return { ...file, mode };
}

export function stationCell(id: 'R2' | 'R3' | 'R4' | 'R5', env: NodeJS.ProcessEnv = process.env): StationCell {
  const path = join(env.SNO_PROFILE_DIR ?? join(homedir(), '.sno'), 'settings.json');
  const fail = (reason: string): never => { throw new SettingsUnavailable(`settings unavailable: ${path}: ${reason}; run sno setup`); };
  const file = readStationSettings(env);
  const mode = file.mode;
  const row = isObject(file.modelCalls) ? file.modelCalls[id] : undefined;
  if (id === 'R5' && row === undefined) return mode === 'rem-enhanced' ? 'off' : 'host';
  if (!isObject(row)) return fail(`modelCalls.${id} is missing`);
  const cell = row[mode];
  if (cell !== 'off' && cell !== 'host' && cell !== 'sno-gpu') return fail(`modelCalls.${id}.${mode} is not off, host or sno-gpu`);
  return cell;
}

export function defaultConfig(home: string = homedir()): Config {
  const claude_home = join(home, '.claude');
  const codex_home = join(home, '.codex');
  return {
    claude_home, codex_home,
    hermes_home: process.env.HERMES_HOME ?? join(home, '.hermes'),
    openclaw_home: process.env.OPENCLAW_STATE_DIR ?? join(home, '.openclaw'),
    claude_root: join(claude_home, 'projects'),
    codex_root: join(codex_home, 'sessions'),
    cursor_root: join(home, '.cursor', 'projects'),
    gemini_root: join(home, '.gemini'),
    grok_root: process.env.GROK_HOME ?? join(home, '.grok'),
    opencode_root: join(process.env.XDG_DATA_HOME ?? join(home, '.local', 'share'), 'opencode'),
    project_names: {},
    time_zone: Intl.DateTimeFormat().resolvedOptions().timeZone,
  };
}

export function validateConfig(value: unknown): Config {
  if (!isObject(value)) throw new Error('config.json: expected an object');
  const result = defaultConfig();
  for (const key of ['claude_home', 'codex_home', 'claude_root', 'codex_root', 'time_zone'] as const) {
    const field = value[key];
    if (typeof field !== 'string' || !field.trim()) throw new Error(`config.json: invalid ${key}`);
    if (key !== 'time_zone' && !isAbsolute(field)) throw new Error(`config.json: ${key} must be absolute`);
    result[key] = field;
  }
  // Existing published stores have no entries for the newly supported agents.
  for (const key of ['hermes_home', 'openclaw_home'] as const) {
    const field = value[key] ?? result[key];
    if (typeof field !== 'string' || !isAbsolute(field)) throw new Error(`config.json: ${key} must be absolute`);
    result[key] = field;
  }
  // Stores written before Cursor support have no cursor_root.
  if (value.cursor_root !== undefined) {
    if (typeof value.cursor_root !== 'string' || !isAbsolute(value.cursor_root)) throw new Error('config.json: cursor_root must be absolute');
    result.cursor_root = value.cursor_root;
  }
  // Existing published stores predate these agent roots.
  for (const key of ['gemini_root', 'grok_root', 'opencode_root'] as const) {
    const field = value[key] ?? result[key];
    if (typeof field !== 'string' || !isAbsolute(field)) throw new Error(`config.json: ${key} must be absolute`);
    result[key] = field;
  }
  if (!isObject(value.project_names)) throw new Error('config.json: invalid project_names');
  for (const [directory, name] of Object.entries(value.project_names)) {
    if (!isAbsolute(directory) || typeof name !== 'string' || !name.trim()) {
      throw new Error('config.json: invalid project_names entry');
    }
    result.project_names[directory] = name;
  }
  try { new Intl.DateTimeFormat('en', { timeZone: result.time_zone }).format(); }
  catch { throw new Error('config.json: invalid time_zone'); }
  return result;
}

export function loadConfig(store: string): Config {
  let value: unknown;
  try { value = JSON.parse(readFileSync(join(store, 'config.json'), 'utf8')); }
  catch { throw new Error('config.json: missing or unparsable; repair it before running'); }
  return validateConfig(value);
}

export function canonicalPath(path: string): string {
  const absolute = resolve(path);
  if (existsSync(absolute)) return realpathSync(absolute);
  const parent = dirname(absolute);
  return join(canonicalPath(parent), relative(parent, absolute));
}

export function isWithin(parent: string, child: string): boolean {
  const suffix = relative(canonicalPath(parent), canonicalPath(child));
  return suffix === '' || (!suffix.startsWith('../') && suffix !== '..' && !isAbsolute(suffix));
}

export function skillRoots(config: Config): string[] {
  return [config.claude_home, config.codex_home, config.hermes_home, config.openclaw_home].map(home => join(home, 'skills'));
}

export function validateRoots(config: Config, store: string): void {
  for (const key of ['claude_root', 'codex_root'] as const) {
    if (isWithin(store, config[key])) throw new Error(`config.json: ${key} lies inside store: ${config[key]}`);
  }
}

export function calendar(now: Date, timeZone: string): { date: string; id: string } {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone, year: 'numeric', month: '2-digit', day: '2-digit',
    hour: '2-digit', minute: '2-digit', hourCycle: 'h23',
  }).formatToParts(now);
  const part = (name: string): string => parts.find(item => item.type === name)?.value ?? '';
  const date = `${part('year')}-${part('month')}-${part('day')}`;
  return { date, id: `${date.replaceAll('-', '')}-${part('hour')}${part('minute')}` };
}
