import { beforeEach, describe, expect, it } from 'vitest';
import type { LiveIssue, LiveState } from './plan';
import { applyKept, keep, keepCommentUp, keptComments, NEWER_MS } from './writes';

const NOW = Date.parse('2026-11-30T12:00:00Z');

function baseState(fetchedAt = new Date(NOW).toISOString()): LiveState {
  return {
    repo: 'amontlabs/silo',
    fetchedAt,
    threads: { 'engine-program-and-clients': 10 },
    issues: {
      10: {
        kind: 'entry', entry: 'engine-program-and-clients', title: 'Engine', state: 'open',
        reason: null, up: 3, comments: 1, author: 'bot', bot: true,
        createdAt: '2026-11-01T00:00:00Z', closedAt: null,
      },
    },
  };
}

beforeEach(() => {
  localStorage.clear();
});

describe('writes.ts', () => {
  it('overlays vote counts, new entry threads, and both feature and technical proposals onto a stale snapshot', () => {
    keep({ n: 10, seq: 1, set: { up: 4 } }, NOW);
    const proposal: LiveIssue = {
      kind: 'technical', entry: null, title: 'Expose boundary metrics', state: 'open',
      reason: null, up: 0, comments: 0, author: 'alice', bot: false,
      createdAt: new Date(NOW).toISOString(), closedAt: null,
    };
    keep({ n: 55, seq: 2, set: proposal }, NOW);
    keep({
      n: 77, seq: 3,
      opens: {
        entry: 'new-entry',
        issue: {
          kind: 'entry', entry: 'new-entry', title: 'New', state: 'open',
          reason: null, up: 0, comments: 0, author: '', bot: true,
          createdAt: new Date(NOW).toISOString(), closedAt: null,
        },
      },
      set: { comments: 1 },
    }, NOW, { id: 901, author: 'alice', avatar: '', bot: false, createdAt: new Date(NOW).toISOString(), text: 'First comment', up: 0 });

    const next = applyKept(baseState(), NOW);
    expect(next.issues[10].up).toBe(4);
    expect(next.issues[55].kind).toBe('technical');
    expect(next.issues[55].title).toBe('Expose boundary metrics');
    expect(next.threads?.['new-entry']).toBe(77);
    expect(next.issues[77].comments).toBe(1);

    const comments = keptComments(77, [], NOW);
    expect(comments.map((c) => c.text)).toEqual(['First comment']);

    keepCommentUp(77, 901, 2, NOW);
    expect(keptComments(77, comments, NOW)[0].up).toBe(2);
  });

  it('lets a sufficiently newer server snapshot supersede older kept writes', () => {
    keep({ n: 10, seq: 1, set: { up: 9 } }, NOW);
    const newer = baseState(new Date(NOW + NEWER_MS + 5_000).toISOString());
    expect(applyKept(newer, NOW + NEWER_MS + 5_000).issues[10].up).toBe(3);
  });
});
