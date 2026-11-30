// The browser side of the Workshop's HTTP contract (`/api/workshop/`).
import type { LiveState, ProposalKind } from './plan';

export const API = '/api/workshop';

export interface Me {
  login: string;
  avatar: string;
}

export interface Comment {
  id: string | number;
  author: string;
  avatar: string;
  bot: boolean;
  createdAt: string;
  text: string;
  up?: number;
}

/** What a write names: an issue by its number, or an entry of the plan by its id (the server finds or opens its thread). */
export type Target = { n: number } | { entry: string };

export interface MyVotes {
  on: boolean;
  comments: (string | number)[];
}

export interface IssueDetail {
  number: number;
  title: string;
  body: string;
  url: string;
  up: number;
  comments: Comment[];
  more?: boolean;
}

export class ApiError extends Error {
  constructor(readonly status: number, readonly code: string, message: string, readonly n: number | null = null) {
    super(message);
  }
}

const FALLBACK: Record<number, string> = {
  400: 'The request was refused.',
  401: 'Sign in again.',
  403: 'Not allowed.',
  404: 'Not found.',
  429: 'GitHub is busy. Try again in a minute.',
  502: 'GitHub did not answer.',
  503: 'Not available.',
};

export const apiConfig = { writeTimeoutMs: 20_000 };

async function request<T>(path: string, init?: RequestInit): Promise<T> {
  return (await respond<T>(path, init)).body;
}

async function respond<T>(path: string, init?: RequestInit): Promise<{ body: T; headers: Headers }> {
  let response: Response;
  const write = init?.method === 'POST';
  const controller = write ? new AbortController() : null;
  const timer = controller ? setTimeout(() => controller.abort(), apiConfig.writeTimeoutMs) : undefined;
  const lost = () => (controller?.signal.aborted ? new ApiError(0, 'timeout', 'No answer.') : new ApiError(0, 'network', 'No connection.'));
  try {
    response = await fetch(`${API}/${path}`, { credentials: 'same-origin', ...init, ...(controller ? { signal: controller.signal } : {}) });
  } catch {
    clearTimeout(timer);
    throw lost();
  }
  if (response.ok) {
    try {
      return { body: (await response.json()) as T, headers: response.headers };
    } catch (error) {
      if (error instanceof SyntaxError) throw error;
      throw lost();
    } finally {
      clearTimeout(timer);
    }
  }
  clearTimeout(timer);
  let code = 'error';
  let message = FALLBACK[response.status] ?? 'Something went wrong.';
  let n: number | null = null;
  try {
    const body = (await response.json()) as { error?: unknown; message?: unknown; n?: unknown };
    if (typeof body.error === 'string') code = body.error;
    if (typeof body.n === 'number' && Number.isSafeInteger(body.n) && body.n > 0) n = body.n;
    if (typeof body.message === 'string' && body.message.trim()) message = body.message;
  } catch {
    // The status alone says enough.
  }
  throw new ApiError(response.status, code, message, n);
}

const STALE_AGE_S = 10;

async function state(fresh = false): Promise<LiveState> {
  const { body, headers } = await respond<LiveState>(fresh ? 'state?fresh=1' : 'state');
  const age = Number(headers.get('Age'));
  return Number.isFinite(age) && age > STALE_AGE_S ? { ...body, old: true } : body;
}

function post<T>(path: string, body: unknown): Promise<T> {
  return request<T>(path, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'X-Workshop': '1' },
    body: JSON.stringify(body),
  });
}

export const api = {
  state,
  me: async (): Promise<Me | null> => {
    if (!hasSessionHint()) return null;
    try {
      return await request<Me>('me', { cache: 'no-store' });
    } catch (error) {
      if (error instanceof ApiError && error.status === 401) return null;
      throw error;
    }
  },
  issue: (n: number) => request<IssueDetail>(`issue?n=${n}`),
  myVote: async (n: number): Promise<MyVotes> => {
    const body = await request<{ on?: unknown; comments?: unknown }>(`vote?n=${n}`, { cache: 'no-store' });
    return { on: body.on === true, comments: Array.isArray(body.comments) ? body.comments.filter((id): id is string | number => typeof id === 'number' || typeof id === 'string') : [] };
  },
  comment: (target: Target, text: string) => post<{ comments?: unknown; id?: unknown; n?: unknown }>('comment', { ...target, text }),
  vote: (target: Target, on: boolean) => post<{ up?: unknown; n?: unknown }>('vote', { ...target, on }),
  commentVote: (n: number, comment: string | number, on: boolean) => post<{ up?: unknown }>('comment-vote', { n, comment, on }),
  suggest: (title: string, text: string, kind: ProposalKind = 'suggestion') => post<{ number: number; kind?: ProposalKind }>('suggest', { title, text, kind }),
  logout: () => post<unknown>('logout', {}),
};

export function loginUrl(hash: string): string {
  return `${API}/login?return=${encodeURIComponent(`/workshop${hash}`)}`;
}

export function hasSessionHint(): boolean {
  if (typeof document === 'undefined') return false;
  return /(?:^|;\s*)workshop-hint=1(?:;|$)/.test(document.cookie);
}
