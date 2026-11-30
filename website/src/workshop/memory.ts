// What the browser remembers between visits so the first frame already shows counts and account.
import { hasSessionHint } from './api';
import type { Me } from './api';
import type { LiveState } from './plan';

const STATE = 'silo-workshop-state';
const PERSON = 'silo-workshop-me';
export const MEMORY_MS = 7 * 24 * 3600_000;
export const memoryConfig = { on: true };

const isObject = (value: unknown): value is Record<string, unknown> => typeof value === 'object' && value !== null && !Array.isArray(value);

function isIssue(value: unknown): boolean {
  return isObject(value)
    && (value.kind === 'entry' || value.kind === 'suggestion' || value.kind === 'technical')
    && typeof value.title === 'string'
    && (value.state === 'open' || value.state === 'closed')
    && typeof value.up === 'number'
    && typeof value.comments === 'number'
    && (value.entry === null || typeof value.entry === 'string');
}

export function isState(value: unknown): value is LiveState {
  return isObject(value)
    && typeof value.repo === 'string'
    && typeof value.fetchedAt === 'string'
    && Number.isFinite(Date.parse(value.fetchedAt))
    && isObject(value.issues)
    && Object.values(value.issues).every(isIssue)
    && isObject(value.threads)
    && Object.values(value.threads).every((n) => typeof n === 'number' && Number.isSafeInteger(n));
}

function read(key: string): unknown {
  if (!memoryConfig.on || typeof window === 'undefined') return null;
  try {
    const raw = localStorage.getItem(key);
    return raw === null ? null : (JSON.parse(raw) as unknown);
  } catch {
    return null;
  }
}

function write(key: string, value: unknown) {
  if (!memoryConfig.on) return;
  try {
    if (value === null) localStorage.removeItem(key);
    else localStorage.setItem(key, JSON.stringify(value));
  } catch {
    // Storage is optional.
  }
}

export function recallState(now: number): LiveState | null {
  const state = read(STATE);
  if (!isState(state) || now - Date.parse(state.fetchedAt) > MEMORY_MS) return null;
  const { old: _old, ...rest } = state;
  return rest;
}

export function rememberState(state: LiveState) {
  const { old: _old, ...rest } = state;
  write(STATE, rest);
}

export function recallPerson(): Me | null {
  if (!hasSessionHint()) return null;
  const person = read(PERSON);
  if (!isObject(person) || typeof person.login !== 'string' || !person.login || typeof person.avatar !== 'string') return null;
  return { login: person.login, avatar: person.avatar };
}

export function rememberPerson(person: Me | null) {
  write(PERSON, person ? { login: person.login, avatar: person.avatar } : null);
}
