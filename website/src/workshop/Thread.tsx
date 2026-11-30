// Shared inline discussion thread: voting, GitHub issue/plan links, optional lazy notes, comments, and reply box.
import { useState } from 'react';
import { repoAddress } from '../../../tools/workshop/model/index.js';
import { loginUrl } from './api';
import type { Comment } from './api';
import { Markdown } from './Markdown';
import { RichText } from './RichText';
import { relativeTime } from './plan';
import type { Row } from './plan';
import type { Workshop } from './useWorkshop';

export function entryGitHubUrl(row: Row, repo: string): string | null {
  if (row.kind !== 'entry' || !row.of) return null;
  const folder = row.of === 'feature' ? 'features' : 'decisions';
  const dir = row.part ? `plan/${row.part}/${folder}` : `plan/${folder}`;
  return `${repoAddress(repo)}/blob/main/${dir}/${row.id}.json`;
}

export function issueGitHubUrl(n: number, repo: string): string {
  return `${repoAddress(repo)}/issues/${n}`;
}

export function Thread({
  row,
  workshop,
  returnHash,
  placeholder = 'Add a comment…',
  showPlanLink = false,
}: {
  row: Row;
  workshop: Workshop;
  returnHash: string;
  placeholder?: string;
  showPlanLink?: boolean;
}) {
  const [notesOpen, setNotesOpen] = useState(false);
  const repo = workshop.live.state?.repo ?? 'amontlabs/silo';
  const detail = row.issue !== null ? workshop.details[row.issue] : undefined;
  const sending = workshop.sending[row.key] ?? [];
  const comments: Comment[] = [
    ...(typeof detail === 'object' ? detail.comments : []),
    ...sending.filter((s) => !(typeof detail === 'object' && detail.comments.some((c) => c.author === s.author && c.text.trim() === s.text.trim()))),
  ];
  const voteCount = workshop.voteCountOf(row);
  const voteOn = workshop.voteOnOf(row);
  const voting = workshop.votePending.has(row.key);
  const draft = workshop.drafts[row.key] ?? '';
  const canWrite = Boolean(workshop.me) && workshop.liveOk && !row.closed;
  const issueUrl = row.issue !== null && row.issue > 0 ? issueGitHubUrl(row.issue, repo) : null;
  const planUrl = showPlanLink ? entryGitHubUrl(row, repo) : null;
  const myCommentVotes = row.issue !== null ? (workshop.commentVotes[row.issue] ?? []) : [];

  const toggleNotes = () => {
    const next = !notesOpen;
    setNotesOpen(next);
    if (next) workshop.wantNotes(true);
  };

  const noteText = typeof workshop.notes === 'object' ? workshop.notes[row.id] : undefined;

  return (
    <div className="ws-thread">
      {row.kind !== 'entry' && typeof detail === 'object' && detail.body ? (
        <div className="ws-prop-body">
          <RichText text={detail.body} className="ws-row-what" />
        </div>
      ) : null}

      <div className="ws-row-actions">
        {workshop.me ? (
          <button
            type="button"
            className="ws-vote-btn"
            aria-label={`Vote (${voteCount ?? 0})`}
            aria-pressed={voteOn}
            disabled={!workshop.liveOk || voting || row.closed}
            onClick={() => void workshop.toggleVote(row)}
          >
            <span aria-hidden="true">👍</span>
            <span>{voteCount ?? '–'}</span>
          </button>
        ) : (
          <a
            className="ws-vote-btn"
            href={loginUrl(returnHash)}
            title="Sign in with GitHub to vote"
          >
            <span aria-hidden="true">👍</span>
            <span>{voteCount ?? '–'}</span>
          </a>
        )}

        <span className="ws-hint">
          {comments.length > 0
            ? `${comments.length} ${comments.length === 1 ? 'comment' : 'comments'}`
            : detail === 'loading'
              ? 'Loading comments…'
              : 'No comments yet'}
        </span>

        <div className="ws-action-links">
          {row.notes ? (
            <button type="button" className="ws-inline-link" onClick={toggleNotes} aria-expanded={notesOpen}>
              {notesOpen ? 'Hide notes' : 'Read notes'}
            </button>
          ) : null}
          {planUrl ? (
            <a className="ws-inline-link" href={planUrl} target="_blank" rel="noopener noreferrer">
              Plan file ↗
            </a>
          ) : null}
          {issueUrl ? (
            <a className="ws-inline-link" href={issueUrl} target="_blank" rel="noopener noreferrer">
              GitHub #{row.issue} ↗
            </a>
          ) : null}
        </div>
      </div>

      {notesOpen ? (
        <div className="ws-notes-box">
          {workshop.notes === 'loading' ? (
            <p className="ws-hint">Loading notes…</p>
          ) : workshop.notes === 'error' || workshop.notes === 'changed' ? (
            <p className="ws-hint">Notes could not load. Reload the page to try again.</p>
          ) : noteText ? (
            <Markdown text={noteText} />
          ) : (
            <p className="ws-hint">No additional notes.</p>
          )}
        </div>
      ) : null}

      <div className="ws-comments">
        {detail === 'error' ? <p className="ws-hint">Comments could not load.</p> : null}
        {comments.map((comment) => {
          const isSending = typeof comment.id === 'string' && comment.id.startsWith('own-');
          const cOn = typeof comment.id === 'number' && myCommentVotes.includes(comment.id);
          const cPending = row.issue !== null && workshop.commentVotePending.has(`${row.issue}:${comment.id}`);
          return (
            <div className={`ws-comment${isSending ? ' is-sending' : ''}`} key={String(comment.id)}>
              <div className="ws-comment-hd">
                <b>{comment.author}</b>
                {comment.bot ? <span className="ws-bot-pill">bot</span> : null}
                <span>· {isSending ? 'sending…' : relativeTime(comment.createdAt)}</span>
                {typeof comment.id === 'number' && row.issue !== null ? (
                  workshop.me ? (
                    <button
                      type="button"
                      className="ws-cvote"
                      aria-label={`Vote on comment (${comment.up ?? 0})`}
                      aria-pressed={cOn}
                      disabled={cPending || !workshop.liveOk}
                      onClick={() => void workshop.toggleCommentVote(row, comment)}
                    >
                      <span aria-hidden="true">👍</span> {comment.up ?? 0}
                    </button>
                  ) : (comment.up ?? 0) > 0 ? (
                    <span className="ws-cvote is-static">👍 {comment.up}</span>
                  ) : null
                ) : null}
              </div>
              <RichText text={comment.text} className="ws-comment-text" />
            </div>
          );
        })}

        {row.closed ? (
          <p className="ws-hint">This thread is closed on GitHub.</p>
        ) : workshop.me ? (
          <form className="ws-comment-form" onSubmit={(event) => void workshop.sendComment(row, event)}>
            <input
              className="ws-field"
              value={draft}
              onChange={(event) => workshop.setDrafts((cur) => ({ ...cur, [row.key]: event.target.value }))}
              placeholder={placeholder}
              disabled={!canWrite}
              maxLength={5000}
              aria-label={placeholder}
            />
            <button type="submit" className="ws-btn-soft" disabled={!canWrite || !draft.trim()}>
              Comment
            </button>
          </form>
        ) : (
          <div className="ws-signin-prompt">
            <a className="ws-btn-soft" href={loginUrl(returnHash)}>
              Sign in with GitHub to comment
            </a>
          </div>
        )}
      </div>
    </div>
  );
}
