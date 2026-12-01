import { accessSync, constants, existsSync, readFileSync, readdirSync } from 'node:fs';
import { homedir } from 'node:os';
import { basename, dirname, isAbsolute, join } from 'node:path';
import { isObject } from './config.ts';
import { hookRecallParts, snoPath } from './cursor.ts';
import type { ParsedLine } from './harvest.ts';
import { gitTop } from './identity.ts';
import type { CommandResult } from './rem-reflect.ts';
import { atomicWrite } from './store.ts';

// Gemini has two runtimes: Antigravity CLI (`agy`) and Gemini CLI (`gemini`). Both keep their files under ~/.gemini.
// agy: <root>/antigravity-cli/brain/<id>/.system_generated/logs/transcript_full.jsonl (one step per line; the
// transcript.jsonl beside it cuts long steps to about 4 KB, which can drop a request's closing tag).
// Gemini CLI: <root>/tmp/<project>/chats/session-<time>-<id8>.jsonl (a header line, then messages and `$set` patches).
export function geminiTranscripts(root: string): string[] {
  const dirs = (path: string): string[] => existsSync(path) ? readdirSync(path).map(name => join(path, name)) : [];
  const agy = dirs(join(root, 'antigravity-cli', 'brain')).map(dir => join(dir, '.system_generated', 'logs', 'transcript_full.jsonl'));
  const cli = dirs(join(root, 'tmp')).flatMap(dir => dirs(join(dir, 'chats')).filter(path => /\/session-[^/]*\.jsonl$/.test(path)));
  return [...agy, ...cli].filter(path => existsSync(path));
}

const isAgy = (path: string): boolean => basename(path) === 'transcript_full.jsonl';

// The conversation id: the brain folder for agy, the header's `sessionId` for Gemini CLI.
export function geminiSessionId(path: string, lines: readonly ParsedLine[]): string | undefined {
  if (isAgy(path)) return basename(dirname(dirname(dirname(path))));
  const id = lines[0]?.record.sessionId;
  return typeof id === 'string' ? id : undefined;
}

// What the user typed: agy wraps it in <USER_REQUEST> beside metadata blocks; Gemini CLI puts hook context in
// <hook_context> blocks inside the same message.
function agyUserText(text: string): string {
  return /<USER_REQUEST>\n?([\s\S]*?)\n?<\/USER_REQUEST>/.exec(text)?.[1] ?? text.replace(/^<USER_REQUEST>\n?/, '');
}
function cliUserText(content: unknown): string {
  const text = typeof content === 'string' ? content
    : Array.isArray(content) ? content.filter(isObject).map(part => typeof part.text === 'string' ? part.text : '').join('\n') : '';
  return text.replace(/<hook_context>[\s\S]*?<\/hook_context>/g, '').trim();
}

const text = (value: string): Record<string, unknown> => ({ type: 'text', text: value });
const user = (content: Record<string, unknown>[], at: unknown): Record<string, unknown> =>
  ({ type: 'user', timestamp: at, message: { role: 'user', content } });
const assistant = (content: Record<string, unknown>[], at: unknown): Record<string, unknown> =>
  ({ type: 'assistant', timestamp: at, message: { role: 'assistant', content } });
const unknown = { type: 'unknown' };

function agyRecord(step: Record<string, unknown>): Record<string, unknown> {
  const content = typeof step.content === 'string' ? step.content : '';
  if (step.type === 'USER_INPUT') return user([text(agyUserText(content))], step.created_at);
  if (step.type === 'PLANNER_RESPONSE' && step.source === 'MODEL') {
    const calls = Array.isArray(step.tool_calls) ? step.tool_calls.filter(isObject) : [];
    return assistant([...(content ? [text(content)] : []),
      ...calls.map(call => ({ type: 'tool_use', name: call.name, input: call.args }))], step.created_at);
  }
  // A GENERIC step is a tool's output; SYSTEM_MESSAGE steps are hook injections and stay out.
  if (step.type === 'GENERIC') return user([{ type: 'tool_result', content }], step.created_at);
  return unknown;
}

function cliRecord(message: Record<string, unknown>): Record<string, unknown> {
  if (message.type === 'user') {
    const typed = cliUserText(message.content);
    // The first user message of every session is Gemini CLI's own <session_context> block, not something typed.
    return typed && !typed.startsWith('<session_context>') ? user([text(typed)], message.timestamp) : unknown;
  }
  if (message.type !== 'gemini') return unknown;
  const calls = Array.isArray(message.toolCalls) ? message.toolCalls.filter(isObject) : [];
  return assistant([...(typeof message.content === 'string' && message.content ? [text(message.content)] : []),
    ...calls.flatMap(call => [{ type: 'tool_use', name: call.name, input: call.args },
      ...(call.result == null ? [] : [{ type: 'tool_result', content: JSON.stringify(call.result) }])])], message.timestamp);
}

// Both formats in Claude's `{type, message: {role, content}}` shape, so every reader stays shared. Gemini CLI's file is
// a change log, replayed as Gemini CLI 0.71.1 does: a message record sets its id, `$patch` updates content and tool
// results, `$rewindTo` drops that id and every later one. Each surviving message sits at the line of its last change;
// the header line stays as it is (it has no `type`) and every other line becomes an unknown row. Ceiling: a `$patch`
// line that updates several messages keeps only the last of them at that line.
export function geminiLines(path: string, lines: readonly ParsedLine[]): ParsedLine[] {
  if (isAgy(path)) return lines.map(line => ({ ...line, record: agyRecord(line.record) }));
  const live = new Map<string, { record: Record<string, unknown>; line: number }>();
  for (const { record, source_line: line } of lines) {
    const patch = record.$patch;
    if (typeof record.$rewindTo === 'string') {
      const ids = [...live.keys()];
      const at = ids.indexOf(record.$rewindTo);
      for (const id of at < 0 ? ids : ids.slice(at)) live.delete(id);
    } else if (isObject(patch)) {
      for (const change of [patch, ...(Array.isArray(patch.updates) ? patch.updates : [])].filter(isObject)) {
        const current = typeof change.id === 'string' ? live.get(change.id) : undefined;
        if (!current || typeof change.id !== 'string') continue;
        const next: Record<string, unknown> = { ...current.record, ...('content' in change ? { content: change.content } : {}) };
        const updates = Array.isArray(change.toolCalls) ? change.toolCalls.filter(isObject) : [];
        if (Array.isArray(next.toolCalls)) {
          next.toolCalls = next.toolCalls.map(call => {
            const update = updates.find(item => isObject(call) && item.id === call.id && 'result' in item);
            return update && isObject(call) ? { ...call, result: update.result } : call;
          });
        }
        live.set(change.id, { record: next, line });
      }
    } else if (typeof record.id === 'string') live.set(record.id, { record, line });
  }
  const final = new Map([...live.values()].map(entry => [entry.line, entry.record]));
  return lines.map((line, index) => {
    const record = final.get(line.source_line);
    return { ...line, record: record ? cliRecord(record) : index === 0 && 'sessionId' in line.record ? line.record : unknown };
  });
}

// One-shot runs started by Station (labeling, review) carry this marker as their first words; agy's plan mode puts
// `/plan ` before them.
export function geminiOneShot(lines: readonly ParsedLine[]): boolean {
  const first = lines.find(line => line.record.type === 'user' && isObject(line.record.message));
  const content = first && isObject(first.record.message) && Array.isArray(first.record.message.content) ? first.record.message.content[0] : undefined;
  return isObject(content) && typeof content.text === 'string' && /^(?:\/\S+\s+)?\[sno-oneshot\]/.test(content.text);
}

// The hook answer for both runtimes: always exit 0 with exactly one JSON object; failures go to stderr.
// The runtime comes from the input: agy sends `conversationId`, Gemini CLI `session_id`. The project is the git root
// of the input's `cwd`. agy calls its PreInvocation hook before every model call: only the first of a message counts.
export function geminiRecall(store: string, firstMessage: boolean, stdin: string, heartbeat: () => string): CommandResult {
  const stderr: string[] = [];
  // A Station one-shot run (labeling, review) passes its marker to every hook; it is not a user session.
  if (process.env.SNO_MEMORY_CHILD === '1') return { code: 0, lines: ['{}'], stderr };
  try {
    const input: unknown = JSON.parse(stdin);
    const fields = isObject(input) ? input : {};
    const agy = typeof fields.conversationId === 'string';
    const session = agy ? fields.conversationId : fields.session_id;
    const answer = (parts: string[]): CommandResult => ({ code: 0, stderr, lines: [JSON.stringify(!parts.length ? {}
      : agy ? { injectSteps: [{ systemMessage: { systemMessage: parts.join('\n') } }] }
        : { hookSpecificOutput: { hookEventName: firstMessage ? 'BeforeAgent' : 'SessionStart', additionalContext: parts.join('\n') } })] });
    if (agy && fields.hookEventName === 'PreInvocation' && fields.invocationNum !== 0) return answer([]);
    const cwd = typeof fields.cwd === 'string' ? gitTop(fields.cwd) : undefined;
    if (typeof session !== 'string' || !cwd) {
      stderr.push(`recall --agent gemini: ${typeof session !== 'string' ? 'no conversationId or session_id' : 'cwd is in no git work tree'}; nothing shown`);
      return answer([]);
    }
    const typed = agy ? fields.lastUserInput : fields.prompt;
    const prompt = typeof typed === 'string' ? cliUserText(typed) : undefined;
    return answer(hookRecallParts(store, 'gemini', firstMessage, { session_id: session, cwd, prompt }, heartbeat, stderr));
  } catch (error) {
    stderr.push(`recall --agent gemini failed: ${error instanceof Error ? error.message : String(error)}; nothing shown`);
    return { code: 0, lines: ['{}'], stderr };
  }
}

export function onPath(name: string): boolean {
  return (process.env.PATH ?? '').split(':').filter(dir => isAbsolute(dir)).some(dir => {
    try { accessSync(join(dir, name), constants.X_OK); return true; } catch { return false; }
  });
}

const ownCommand = (command: unknown): boolean => typeof command === 'string' && command.includes('rem-reflect recall --agent gemini');
// A file that exists but does not parse is never rewritten.
function readJson(path: string): Record<string, unknown> {
  if (!existsSync(path)) return {};
  const value: unknown = JSON.parse(readFileSync(path, 'utf8'));
  if (!isObject(value)) throw new Error(`${path}: expected a JSON object`);
  return value;
}

// agy: the named group `sno-rem-reflect` in ~/.gemini/config/hooks.json, replaced whole; every other group is kept.
function installAgy(sno: string): string {
  const path = join(homedir(), '.gemini', 'config', 'hooks.json');
  const file = readJson(path);
  file['sno-rem-reflect'] = {
    SessionStart: [{ type: 'command', command: `'${sno}' rem-reflect recall --agent gemini`, timeout: 15 }],
    PreInvocation: [{ type: 'command', command: `'${sno}' rem-reflect recall --agent gemini --first-message`, timeout: 8 }],
  };
  atomicWrite(path, `${JSON.stringify(file, null, 2)}\n`);
  return `wrote the sno-rem-reflect SessionStart and PreInvocation lesson-recall hooks to ${path}`;
}

// Gemini CLI: our handler in `hooks.SessionStart` and `hooks.BeforeAgent` of ~/.gemini/settings.json, replaced in
// place; every other handler and settings key is kept.
function installGeminiCli(sno: string): string {
  const path = join(homedir(), '.gemini', 'settings.json');
  const file = readJson(path);
  const hooks = isObject(file.hooks) ? file.hooks : {};
  const entries = {
    SessionStart: { type: 'command', name: 'sno-rem-reflect', command: `'${sno}' rem-reflect recall --agent gemini`, timeout: 15000 },
    BeforeAgent: { type: 'command', name: 'sno-rem-reflect', command: `'${sno}' rem-reflect recall --agent gemini --first-message`, timeout: 8000 },
  };
  for (const [event, entry] of Object.entries(entries)) {
    const groups: unknown[] = Array.isArray(hooks[event]) ? hooks[event] : [];
    let placed = false;
    for (const group of groups) {
      if (!isObject(group) || !Array.isArray(group.hooks)) continue;
      group.hooks = group.hooks.flatMap(handler => {
        if (!isObject(handler) || !ownCommand(handler.command)) return [handler];
        if (placed) return [];
        placed = true;
        return [entry];
      });
    }
    hooks[event] = placed ? groups.filter(group => !isObject(group) || !Array.isArray(group.hooks) || group.hooks.length)
      : [...groups, { hooks: [entry] }];
  }
  atomicWrite(path, `${JSON.stringify({ ...file, hooks }, null, 2)}\n`);
  return `wrote the SessionStart and BeforeAgent lesson-recall hooks to ${path}`;
}

// `sno rem-reflect recall install`, Gemini part: hooks for each runtime on PATH (~/.gemini alone proves no install).
// A runtime whose file cannot be read is reported and left unchanged; the other runtime is still written.
export function installGeminiHooks(): CommandResult {
  const lines: string[] = [];
  let code = 0;
  for (const [runtime, install] of [['agy', installAgy], ['gemini', installGeminiCli]] as const) {
    if (!onPath(runtime)) continue;
    try { lines.push(install(snoPath())); }
    catch (error) { code = 1; lines.push(`recall install (${runtime}): ${error instanceof Error ? error.message : String(error)}; left unchanged`); }
  }
  return { code, lines };
}
