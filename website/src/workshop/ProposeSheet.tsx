// Collapsible proposal drawer for submitting a feature (`workshop:suggestion`) or technical idea (`workshop:technical`).
import type { FormEvent } from 'react';
import { loginUrl } from './api';
import type { ProposalKind } from './plan';
import type { Workshop } from './useWorkshop';

export function ProposeSheet({
  kind,
  onKind,
  onClose,
  onSubmitted,
  workshop,
  returnHash,
}: {
  kind: ProposalKind;
  onKind: (kind: ProposalKind) => void;
  onClose: () => void;
  onSubmitted: (kind: ProposalKind, issueNumber: number) => void;
  workshop: Workshop;
  returnHash: string;
}) {
  const isTech = kind === 'technical';
  const sending = workshop.proposalsSending.length > 0;
  const canSend = Boolean(workshop.me) && workshop.liveOk && !sending;

  const submit = async (event: FormEvent) => {
    const number = await workshop.sendProposal(kind, event);
    if (number !== null) onSubmitted(kind, number);
  };

  return (
    <section className="ws-propose-sheet" aria-label={isTech ? 'Propose a technical idea' : 'Propose a feature'}>
      <div className="ws-propose-top">
        <span className="ws-propose-title">{isTech ? 'Propose a technical idea' : 'Propose a feature'}</span>
        <div className="ws-propose-right">
          <div className="ws-seg" role="group" aria-label="Proposal type">
            <button type="button" aria-pressed={!isTech} onClick={() => onKind('suggestion')}>Feature</button>
            <button type="button" aria-pressed={isTech} onClick={() => onKind('technical')}>Technical</button>
          </div>
          <button type="button" className="ws-btn-ghost" onClick={onClose}>Close</button>
        </div>
      </div>

      {workshop.me ? (
        <form className="ws-propose-form" onSubmit={(event) => void submit(event)}>
          <input
            className="ws-field"
            name="title"
            required
            maxLength={120}
            value={workshop.proposeDraft.title}
            onChange={(event) => workshop.setProposeDraft((cur) => ({ ...cur, title: event.target.value }))}
            placeholder={isTech ? 'Technical question, guarantee, or architecture suggestion' : 'Name the feature'}
            disabled={!canSend}
          />
          <textarea
            className="ws-field"
            name="body"
            rows={2}
            maxLength={5000}
            value={workshop.proposeDraft.text}
            onChange={(event) => workshop.setProposeDraft((cur) => ({ ...cur, text: event.target.value }))}
            placeholder={isTech ? 'What problem or tradeoff does it address?' : 'What should it do, and why?'}
            disabled={!canSend}
          />
          <div className="ws-propose-foot">
            <span className="ws-hint">
              Opens a GitHub issue labelled <code>{isTech ? 'workshop:technical' : 'workshop:suggestion'}</code>
            </span>
            <button type="submit" className="ws-btn-primary" disabled={!canSend || !workshop.proposeDraft.title.trim()}>
              {sending ? 'Submitting…' : 'Submit proposal'}
            </button>
          </div>
        </form>
      ) : (
        <div className="ws-propose-foot">
          <span className="ws-hint">
            Proposals open a public GitHub issue labelled <code>{isTech ? 'workshop:technical' : 'workshop:suggestion'}</code>.
          </span>
          <a className="ws-btn-primary" href={loginUrl(returnHash)}>
            Sign in with GitHub
          </a>
        </div>
      )}
    </section>
  );
}
