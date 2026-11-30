// Confirmed writes kept beside the remembered server snapshot so votes, comments, and proposals
// appear immediately even when a CDN cache serves a slightly older snapshot.
import type { Comment } from './api';
import type { LiveIssue, LiveState } from './plan';

export const KEEP_MS = 6 * 60_000;
export const KEEP_FIELDS_MS = 24 * 3600_000;
export const NEWER_MS = 60_000;
const KEY = 'silo-workshop-writes-2';

export interface Write {
  n: number;
  at: number;
  seq?: number;
  set: Partial<LiveIssue>;
  opens?: { entry: string; issue: LiveIssue };
}

interface Store {
  writes: Write[];
  comments: { n: number; at: number; comment: Comment }[];
  ups: { n: number; id: string | number; at: number; up: number }[];
}

const empty = (): Store => ({ writes: [], comments: [], ups: [] });
let held: Store | null = null;
let refused = false;

function fresh(store: Store, now: number): Store {
  return {
    writes: store.writes.filter((write) => now >= write.at && now - write.at < KEEP_FIELDS_MS),
    comments: store.comments.filter((kept) => now >= kept.at && now - kept.at < KEEP_MS),
    ups: store.ups.filter((kept) => now >= kept.at && now - kept.at < KEEP_MS),
  };
}

function valid(raw: unknown): Store {
  const store = empty();
  if (typeof raw !== 'object' || raw === null) return store;
  const { writes, comments, ups } = raw as Partial<Store>;
  if (Array.isArray(writes)) store.writes = writes.filter((w) => w && typeof w.n === 'number' && typeof w.at === 'number' && typeof w.set === 'object' && w.set !== null);
  if (Array.isArray(comments)) store.comments = comments.filter((c) => c && typeof c.n === 'number' && typeof c.at === 'number' && c.comment);
  if (Array.isArray(ups)) store.ups = ups.filter((u) => u && typeof u.n === 'number' && typeof u.at === 'number' && typeof u.up === 'number' && (typeof u.id === 'number' || typeof u.id === 'string'));
  return store;
}

function read(now: number): Store {
  if (typeof window === 'undefined') return empty();
  try {
    if (refused && held) return fresh(held, now);
    const raw = localStorage.getItem(KEY);
    return fresh(raw === null ? empty() : valid(JSON.parse(raw)), now);
  } catch {
    return fresh(held ?? empty(), now);
  }
}

function write(store: Store) {
  held = store;
  try {
    localStorage.setItem(KEY, JSON.stringify(store));
  } catch {
    refused = true;
  }
}

export function keep(write$: Omit<Write, 'at'>, now: number, comment?: Comment, at: number = now) {
  if (write$.n <= 0) return;
  const store = read(now);
  store.writes.push({ ...write$, at });
  if (comment) store.comments.push({ n: write$.n, at, comment });
  write(store);
}

export function keepCommentUp(n: number, id: string | number, up: number, now: number) {
  if (n <= 0) return;
  const store = read(now);
  store.ups.push({ n, id, at: now, up });
  write(store);
}

function isWhole(issue: Partial<LiveIssue>): issue is LiveIssue {
  return typeof issue.kind === 'string' && typeof issue.title === 'string' && typeof issue.state === 'string'
    && typeof issue.up === 'number' && typeof issue.comments === 'number';
}

export function applyKept(state: LiveState, now: number): LiveState {
  const fetched = Date.parse(state.fetchedAt);
  const writes = read(now).writes.filter((item) => !(fetched > item.at + NEWER_MS)).sort((a, b) => a.at - b.at || (a.seq ?? 0) - (b.seq ?? 0));
  if (!writes.length) return state;
  const issues = { ...state.issues };
  const threads = { ...state.threads };
  for (const item of writes) {
    const opens = item.opens;
    if (opens && !(item.n in issues)) issues[item.n] = opens.issue;
    if (opens && threads[opens.entry] === undefined) threads[opens.entry] = item.n;
    const issue = issues[item.n];
    if (issue) issues[item.n] = { ...issue, ...item.set };
    else if (isWhole(item.set)) issues[item.n] = item.set;
  }
  return { ...state, issues, threads };
}

export function newerAnswer(current: LiveState | null, answer: LiveState): LiveState {
  if (current && Date.parse(current.fetchedAt) > Date.parse(answer.fetchedAt)) return current;
  const { old: _old, ...next } = answer;
  return { ...next, issues: next.issues ?? {} };
}

export function keptComments(n: number, comments: Comment[], now: number): Comment[] {
  const store = read(now);
  const mine = store.comments.filter((kept) => kept.n === n).map((kept) => kept.comment);
  const missing = mine.filter((own) => !comments.some((c) => c.author === own.author && c.text.trim() === own.text.trim()));
  const all = missing.length ? [...comments, ...missing] : comments;
  const ups = store.ups.filter((kept) => kept.n === n && !(now > kept.at + NEWER_MS)).sort((a, b) => a.at - b.at);
  if (!ups.length) return all;
  return all.map((comment) => {
    const set = ups.filter((kept) => String(kept.id) === String(comment.id)).pop();
    return set ? { ...comment, up: set.up } : comment;
  });
}
