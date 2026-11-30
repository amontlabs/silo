// Live GitHub state, comments, votes, proposals (feature & technical), and lazy Notes chunk.
import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import type { FormEvent } from 'react';
import { api, ApiError, hasSessionHint } from './api';
import type { Comment, IssueDetail, Me, MyVotes, Target } from './api';
import { recallPerson, recallState, rememberPerson, rememberState } from './memory';
import { applyKept, keep, keepCommentUp, keptComments, newerAnswer } from './writes';
import type { Write } from './writes';
import { allRows, buildPlan } from './plan';
import type { BuildData, LiveIssue, LiveState, Notes, ProposalKind, Row } from './plan';
import { SiteChanged } from './chunks';

export type ChunkState<T> = T | 'loading' | 'error' | 'changed' | undefined;
export type Live = { load: 'pending' | 'answered' | 'failed'; state: LiveState | null };
type MeAnswer = Me | null | undefined | 'error';
export type Detail = IssueDetail | 'loading' | 'error';

export function putBack(failed: string, now: string): string {
  if (now === '') return failed;
  if (failed === '') return now;
  return `${failed}\n\n${now}`;
}

export const pageConfig = { reload: () => location.reload() };
export const loadConfig = { retryMs: 1500 };

const NOTICE_MS = 8000;
const FRESH_MS = 4000;
const OLD_MS = 2 * 60_000;

function takeSigninFailure(): boolean {
  if (typeof location === 'undefined') return false;
  const params = new URLSearchParams(location.search);
  if (params.get('signin') !== 'failed') return false;
  params.delete('signin');
  const search = params.toString();
  history.replaceState(null, '', `${location.pathname}${search ? `?${search}` : ''}${location.hash}`);
  return true;
}

function useChunk<T extends object>(load: () => Promise<T>): [ChunkState<T>, (again?: boolean) => void] {
  const [value, setValue] = useState<ChunkState<T>>(undefined);
  const current = useRef(value);
  current.current = value;
  const want = useCallback((again = false) => {
    const now = current.current;
    if (now === 'loading' || now === 'changed' || typeof now === 'object' || (now === 'error' && !again)) return;
    current.current = 'loading';
    setValue('loading');
    load().then((loaded) => setValue(loaded), (error: unknown) => setValue(error instanceof SiteChanged ? 'changed' : 'error'));
  }, [load]);
  return [value, want];
}

export interface PendingProposal {
  id: number;
  kind: ProposalKind;
  title: string;
  body: string;
  author: string;
}

export function useWorkshop(
  data: BuildData,
  openKeys: ReadonlySet<string>,
  loadNotes: () => Promise<Notes> = () => Promise.resolve({}),
) {
  const [loaded, setLoaded] = useState<{ load: Live['load']; answer: LiveState | null; fresh: boolean }>(() => ({
    load: 'pending',
    answer: recallState(Date.now()),
    fresh: false,
  }));
  const [writesTick, setWritesTick] = useState(0);
  const shownState = useMemo(() => (loaded.answer ? applyKept(loaded.answer, Date.now()) : null), [loaded.answer, writesTick]);
  const live: Live = useMemo(() => ({ load: loaded.load, state: shownState }), [loaded.load, shownState]);

  const [answer, setMe] = useState<MeAnswer>(undefined);
  const [remembered] = useState(recallPerson);
  const meKnown = answer !== undefined && answer !== 'error';
  const me: Me | null | undefined = meKnown ? answer : !hasSessionHint() ? null : remembered ?? (answer === 'error' ? null : undefined);

  const [details, setDetails] = useState<Record<number, Detail>>({});
  const detailRef = useRef(details);
  detailRef.current = details;

  const [notice, setNotice] = useState<string | null>(null);
  const [sending, setSending] = useState<Record<string, Comment[]>>({});
  const [votePending, setVotePending] = useState<ReadonlySet<string>>(new Set());
  const [voteOwn, setVoteOwn] = useState<Record<string, { on: boolean; delta: number }>>({});
  const [commentVotePending, setCommentVotePending] = useState<ReadonlySet<string>>(new Set());
  const [proposalsSending, setProposalsSending] = useState<PendingProposal[]>([]);
  const [drafts, setDrafts] = useState<Record<string, string>>({});
  const [proposeDraft, setProposeDraft] = useState({ title: '', text: '' });
  const [announce, setAnnounce] = useState('');
  const [votes, setVotes] = useState<Record<number, boolean>>({});
  const [commentVotes, setCommentVotes] = useState<Record<number, readonly (string | number)[]>>({});
  const [closedKeys, setClosedKeys] = useState<ReadonlySet<string>>(new Set());
  const [signinFailed] = useState(takeSigninFailure);
  const [offline, setOffline] = useState(false);

  const liveOk = live.state !== null;
  const waiting = !liveOk && live.load === 'pending' && !offline;
  const liveRefOk = useRef(liveOk);
  liveRefOk.current = liveOk;

  const plan = useMemo(() => buildPlan(data, live.state, closedKeys), [data, live.state, closedKeys]);
  const rows = useMemo(() => allRows(plan), [plan]);
  const rowByKey = useMemo(() => new Map(rows.map((row) => [row.key, row])), [rows]);

  const [notes, wantNotes] = useChunk(loadNotes);

  const mounted = useRef(true);
  const loading = useRef(false);
  const show = useCallback((state: LiveState) => {
    setLoaded((current) => {
      const next = newerAnswer(current.answer, state);
      return next === current.answer ? current : { ...current, answer: next };
    });
  }, []);

  const askMe = useCallback(() => {
    api.me().then(
      (who) => { if (mounted.current) setMe(who); },
      () => { if (mounted.current) setMe((current) => (current === undefined ? 'error' : current)); },
    );
  }, []);

  const load = useCallback(async () => {
    if (loading.current) return;
    loading.current = true;
    setLoaded((current) => (current.load === 'pending' ? current : { ...current, load: 'pending' }));
    let first: LiveState | null = null;
    try {
      first = await api.state();
    } catch (error) {
      if (!(error instanceof ApiError && error.code === 'not_configured')) {
        await new Promise((resolve) => setTimeout(resolve, loadConfig.retryMs));
        if (mounted.current) first = await api.state().catch(() => null);
      }
    }
    loading.current = false;
    if (!mounted.current) return;
    if (!first) {
      setLoaded((current) => ({ ...current, load: 'failed' }));
      setOffline(true);
      return;
    }
    setOffline(false);
    show(first);
    const old = first.old === true || Date.now() - Date.parse(first.fetchedAt) > OLD_MS;
    setLoaded((current) => ({ ...current, load: 'answered', fresh: old }));
    if (!old) return;
    const done = () => { if (mounted.current) setLoaded((current) => ({ ...current, fresh: false })); };
    api.state(true).then((fresh) => { if (mounted.current) show(fresh); done(); }, done);
  }, [show]);

  useEffect(() => {
    mounted.current = true;
    void load();
    askMe();
    return () => { mounted.current = false; };
  }, []);

  const retry = useCallback(() => {
    void load();
    if (answer === 'error') askMe();
  }, [load, askMe, answer]);

  useEffect(() => {
    if (loaded.answer) rememberState(loaded.answer);
  }, [loaded.answer]);

  useEffect(() => {
    if (answer === null || (answer !== undefined && answer !== 'error')) rememberPerson(answer);
  }, [answer]);

  useEffect(() => {
    if (!notice) return;
    const timer = setTimeout(() => setNotice(null), NOTICE_MS);
    return () => clearTimeout(timer);
  }, [notice]);

  const fetched = useRef(new Map<number, number>());
  const fetching = useRef(new Set<number>());
  const loadDetail = useCallback((n: number, force = false) => {
    if (n <= 0 || fetching.current.has(n)) return;
    const at = fetched.current.get(n);
    if (!force && at !== undefined && Date.now() - at < FRESH_MS) return;
    fetching.current.add(n);
    setDetails((current) => (typeof current[n] === 'object' ? current : { ...current, [n]: 'loading' }));
    api.issue(n).then(
      (detail) => {
        fetched.current.set(n, Date.now());
        setDetails((current) => ({ ...current, [n]: { ...detail, comments: keptComments(n, detail.comments ?? [], Date.now()) } }));
      },
      () => setDetails((current) => (typeof current[n] === 'object' ? current : { ...current, [n]: 'error' })),
    ).finally(() => fetching.current.delete(n));
  }, []);

  const noteVotes = (n: number, mine: MyVotes) => {
    setVotes((current) => (n in current ? current : { ...current, [n]: mine.on }));
    setCommentVotes((current) => (n in current ? current : { ...current, [n]: mine.comments }));
  };

  const signedInAs = meKnown && answer ? answer.login : null;
  const askedVotesRef = useRef(new Set<number>());
  const askVotes = useCallback((n: number) => {
    if (askedVotesRef.current.has(n)) return;
    askedVotesRef.current.add(n);
    api.myVote(n).then(
      (mine) => noteVotes(n, mine),
      (error) => {
        askedVotesRef.current.delete(n);
        if (error instanceof ApiError && error.status === 401) {
          setMe(null);
          setVotes({});
          setCommentVotes({});
          rememberPerson(null);
        }
      },
    );
  }, []);

  // Load issue details and user's vote status for every currently expanded row.
  useEffect(() => {
    if (!liveOk) return;
    for (const key of openKeys) {
      const row = rowByKey.get(key);
      const n = row?.issue;
      if (n != null && n > 0) {
        loadDetail(n);
        if (signedInAs) askVotes(n);
      }
    }
  }, [liveOk, openKeys, rowByKey, signedInAs, loadDetail, askVotes]);

  const shownRef = useRef(shownState);
  shownRef.current = shownState;
  const count = (answered: unknown, fallback: number) => (typeof answered === 'number' && Number.isInteger(answered) && answered >= 0 ? answered : fallback);
  const sentRef = useRef(0);
  const sending$ = () => ({ at: Date.now(), seq: (sentRef.current += 1) });

  const remember = (write: Omit<Write, 'at' | 'seq'>, sent: { at: number; seq: number }, comment?: Comment) => {
    keep({ ...write, seq: sent.seq }, Date.now(), comment, sent.at);
    setWritesTick((tick) => tick + 1);
  };

  function signedOut() {
    setMe(null);
    rememberPerson(null);
    setVotes({});
    setCommentVotes({});
    askedVotesRef.current.clear();
    setNotice('Sign in again.');
  }

  const ownComment = (text: string): Comment | null => (me
    ? { id: `own-${Date.now()}-${Math.random().toString(36).slice(2)}`, author: me.login, avatar: me.avatar, bot: false, createdAt: new Date().toISOString(), text, up: 0 }
    : null);

  const startSending = (key: string, comment: Comment | null) => {
    if (comment) setSending((current) => ({ ...current, [key]: [...(current[key] ?? []), comment] }));
  };
  const stopSending = (key: string, comment: Comment | null) => {
    if (comment) setSending((current) => ({ ...current, [key]: (current[key] ?? []).filter((c) => c.id !== comment.id) }));
  };

  const confirmComment = (row: Row, n: number, comment: Comment | null) => {
    if (!comment) return;
    setDetails((current) => {
      const detail = current[n];
      if (typeof detail === 'object') {
        if (detail.comments.some((c) => c.id === comment.id || (c.author === comment.author && c.text.trim() === comment.text.trim()))) return current;
        return { ...current, [n]: { ...detail, comments: [...detail.comments, comment] } };
      }
      return row.issue === null ? { ...current, [n]: { number: n, title: row.name, body: '', url: '', up: 0, comments: [comment] } } : current;
    });
  };

  const failed = (what: string, error: unknown) => {
    if (error instanceof ApiError && error.status === 401) {
      signedOut();
      return;
    }
    const message = error instanceof ApiError ? error.message : 'Something went wrong.';
    setNotice(`${what}: not saved. ${message}`);
  };

  const targetOf = (row: Row): Target | null => {
    if (row.kind === 'entry') return { entry: row.id };
    return row.issue !== null && row.issue > 0 ? { n: row.issue } : null;
  };

  const threadOf = (row: Row, answered: { n?: unknown } | undefined): number | null => {
    const n = answered?.n;
    if (typeof n === 'number' && Number.isSafeInteger(n) && n > 0) return n;
    return row.issue !== null && row.issue > 0 ? row.issue : null;
  };

  const opened = (row: Row, n: number): Pick<Write, 'opens'> => (row.issue === n ? {} : {
    opens: {
      entry: row.id,
      issue: { kind: 'entry', entry: row.id, title: row.name, state: 'open', reason: null, up: 0, comments: 0, author: '', bot: true, createdAt: new Date().toISOString(), closedAt: null },
    },
  });

  const refusedClosed = (row: Row, error: unknown, sent: { at: number; seq: number }) => {
    if (!(error instanceof ApiError && error.status === 403 && error.code === 'closed')) return false;
    setClosedKeys((current) => new Set(current).add(row.key));
    const n = error.n ?? row.issue;
    if (n !== null && n > 0 && row.issue !== n) remember({ n, ...opened(row, n), set: {} }, sent);
    return true;
  };

  const sendComment = async (row: Row, event: FormEvent) => {
    event.preventDefault();
    const target = targetOf(row);
    const typed = drafts[row.key] ?? '';
    const text = typed.trim();
    const own = ownComment(text);
    if (!target || !text || !own) return;
    const sent = sending$();
    setDrafts((current) => ({ ...current, [row.key]: '' }));
    startSending(row.key, own);
    setAnnounce('Sending comment');
    try {
      const answered = await api.comment(target, text);
      const n = threadOf(row, answered);
      if (n === null) throw new Error('No thread answered.');
      const confirmed = { ...own, ...(typeof answered?.id === 'number' ? { id: answered.id } : {}), createdAt: new Date().toISOString() };
      confirmComment(row, n, confirmed);
      remember({ n, ...opened(row, n), set: { comments: count(answered?.comments, (shownRef.current?.issues[n]?.comments ?? 0) + 1) } }, sent, confirmed);
    } catch (error) {
      setDrafts((current) => ({ ...current, [row.key]: putBack(typed, current[row.key] ?? '') }));
      if (!refusedClosed(row, error, sent)) failed('Comment', error);
    } finally {
      stopSending(row.key, own);
    }
  };

  const votingRef = useRef(new Set<string>());
  const setOwnVote = (key: string, own: { on: boolean; delta: number } | null) => setVoteOwn((current) => {
    const { [key]: _gone, ...rest } = current;
    return own ? { ...rest, [key]: own } : rest;
  });

  const toggleVote = async (row: Row) => {
    const target = targetOf(row);
    if (!target || !me || votingRef.current.has(row.key)) return;
    votingRef.current.add(row.key);
    const sent = sending$();
    setVotePending(new Set(votingRef.current));
    setAnnounce('Sending vote');
    try {
      const known = row.issue !== null ? votes[row.issue] : false;
      const was = known !== undefined ? known : row.issue !== null ? (await api.myVote(row.issue)).on : false;
      const on = !was;
      const shown = row.up ?? 0;
      setOwnVote(row.key, { on, delta: on ? 1 : Math.max(0, shown - 1) - shown });
      const answered = await api.vote(target, on);
      const n = threadOf(row, answered);
      if (n === null) throw new Error('No thread answered.');
      setVotes((current) => ({ ...current, [n]: on }));
      remember({ n, ...opened(row, n), set: { up: count(answered?.up, Math.max(0, (shownRef.current?.issues[n]?.up ?? 0) + (on ? 1 : -1))) } }, sent);
    } catch (error) {
      if (!refusedClosed(row, error, sent)) failed('Vote', error);
    } finally {
      votingRef.current.delete(row.key);
      setOwnVote(row.key, null);
      setVotePending(new Set(votingRef.current));
    }
  };

  const commentVotingRef = useRef(new Set<string>());
  const toggleCommentVote = async (row: Row, comment: Comment) => {
    const n = row.issue;
    const id = comment.id;
    if (n === null || n <= 0 || typeof id !== 'number' || !me) return;
    const pending = `${n}:${id}`;
    if (commentVotingRef.current.has(pending)) return;
    commentVotingRef.current.add(pending);
    setCommentVotePending(new Set(commentVotingRef.current));
    const bump = (delta: number, on: boolean) => {
      setDetails((current) => {
        const detail = current[n];
        return typeof detail === 'object' ? { ...current, [n]: { ...detail, comments: detail.comments.map((c) => (c.id === id ? { ...c, up: Math.max(0, (c.up ?? 0) + delta) } : c)) } } : current;
      });
      setCommentVotes((current) => {
        const others = (current[n] ?? []).filter((other) => other !== id);
        return { ...current, [n]: on ? [...others, id] : others };
      });
    };
    let revert: (() => void) | null = null;
    try {
      let mine = commentVotes[n];
      if (mine === undefined) {
        const asked = await api.myVote(n);
        noteVotes(n, asked);
        mine = asked.comments;
      }
      const was = mine.includes(id);
      const on = !was;
      const delta = on ? 1 : -1;
      bump(delta, on);
      revert = () => bump(-delta, was);
      const answered = await api.commentVote(n, id, on);
      const shown = (detailRef.current[n] as IssueDetail | undefined)?.comments.find((c) => c.id === id)?.up ?? 0;
      const up = count(answered?.up, shown);
      revert = null;
      setDetails((current) => {
        const detail = current[n];
        return typeof detail === 'object' ? { ...current, [n]: { ...detail, comments: detail.comments.map((c) => (c.id === id ? { ...c, up } : c)) } } : current;
      });
      keepCommentUp(n, id, up, Date.now());
    } catch (error) {
      revert?.();
      failed('Vote', error);
    } finally {
      commentVotingRef.current.delete(pending);
      setCommentVotePending(new Set(commentVotingRef.current));
    }
  };

  const sendProposal = async (kind: ProposalKind, event: FormEvent): Promise<number | null> => {
    event.preventDefault();
    const typed = proposeDraft;
    const title = typed.title.trim();
    const text = typed.text.trim();
    if (!title || !me || !live.state) return null;
    const id = Date.now() + Math.random();
    const sent = sending$();
    const author = me.login;
    setProposalsSending((current) => [...current, { id, kind, title, body: text, author }]);
    setProposeDraft({ title: '', text: '' });
    setAnnounce('Sending proposal');
    try {
      const { number } = await api.suggest(title, text, kind);
      const issue: LiveIssue = { kind, entry: null, title, state: 'open', reason: null, up: 0, comments: 0, author, bot: false, createdAt: new Date().toISOString(), closedAt: null };
      setDetails((current) => ({ ...current, [number]: { number, title, body: text, url: '', up: 0, comments: [] } }));
      remember({ n: number, set: issue }, sent);
      return number;
    } catch (error) {
      setProposeDraft((current) => (current.title === ''
        ? { title: typed.title, text: putBack(typed.text, current.text) }
        : { title: current.title, text: putBack(putBack(typed.title, typed.text), current.text) }));
      failed('Proposal', error);
      return null;
    } finally {
      setProposalsSending((current) => current.filter((item) => item.id !== id));
    }
  };

  const signOut = async () => {
    try {
      await api.logout();
      setMe(null);
      rememberPerson(null);
      setVotes({});
      setCommentVotes({});
      askedVotesRef.current.clear();
    } catch (error) {
      if (error instanceof ApiError && error.status === 401) signedOut();
      else setNotice('Could not sign out.');
    }
  };

  const voteCountOf = (row: Row): number | null => {
    if (row.up === null && !liveOk) return null;
    const base = row.up ?? 0;
    const delta = voteOwn[row.key]?.delta ?? 0;
    return Math.max(0, base + delta);
  };

  const voteOnOf = (row: Row): boolean => {
    if (row.key in voteOwn) return voteOwn[row.key].on;
    return row.issue !== null ? votes[row.issue] === true : false;
  };

  return {
    live,
    liveOk,
    waiting,
    offline,
    me,
    retry,
    plan,
    rowByKey,
    details,
    notes,
    wantNotes,
    sending,
    votePending,
    voteCountOf,
    voteOnOf,
    commentVotes,
    commentVotePending,
    toggleCommentVote,
    proposalsSending,
    notice,
    drafts,
    setDrafts,
    proposeDraft,
    setProposeDraft,
    announce,
    signinFailed,
    sendComment,
    toggleVote,
    sendProposal,
    signOut,
  };
}

export type Workshop = ReturnType<typeof useWorkshop>;
