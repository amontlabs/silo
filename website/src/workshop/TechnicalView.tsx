// Technical view: 3 scannable bands with zero nested sub-tabs:
// 1) 4-card Architecture stack
// 2) Guarantees ledger (Validated / Not yet / All) with direct GitHub code links
// 3) Decisions & technical proposals (Open for input / Decided / Proposed + search across all decisions)
import { repoAddress } from '../../../tools/workshop/model/index.js';
import { ARCH_CARDS, decidedHighlightsOf, formatCheckMethod, openDecisionsOf } from './plan';
import type { Guarantee, Plan, ProposalKind, Row } from './plan';
import type { DecisionFilter } from './routes';
import { ProposalsList } from './FeaturesView';
import { Thread } from './Thread';
import type { Workshop } from './useWorkshop';
import { UpMark } from './UpMark';

export type GuaranteeFilter = 'validated' | 'unvalidated' | 'all';

function fileLabel(path: string): string {
  const parts = path.split('/');
  return parts[parts.length - 1] ?? path;
}

function decisionMatches(row: Row, needle: string, partTitle: string): boolean {
  return (row.headline?.toLowerCase().includes(needle) ?? false)
    || (row.summary?.toLowerCase().includes(needle) ?? false)
    || row.name.toLowerCase().includes(needle)
    || (row.what?.toLowerCase().includes(needle) ?? false)
    || row.id.toLowerCase().includes(needle)
    || partTitle.toLowerCase().includes(needle);
}

export function TechnicalView({
  plan,
  guarFilter,
  decFilter,
  search,
  openRows,
  onGuarFilter,
  onDecFilter,
  onSearch,
  onToggleRow,
  onOpenPartOnMap,
  onOpenPropose,
  workshop,
  returnHash,
}: {
  plan: Plan;
  guarFilter: GuaranteeFilter;
  decFilter: DecisionFilter;
  search: string;
  openRows: ReadonlySet<string>;
  onGuarFilter: (filter: GuaranteeFilter) => void;
  onDecFilter: (filter: DecisionFilter) => void;
  onSearch: (q: string) => void;
  onToggleRow: (key: string) => void;
  onOpenPartOnMap: (partId: string) => void;
  onOpenPropose: (kind: ProposalKind) => void;
  workshop: Workshop;
  returnHash: string;
}) {
  const repo = workshop.live.state?.repo ?? 'amontlabs/silo';
  const repoUrl = repoAddress(repo);

  const visibleGuarantees: Guarantee[] = plan.guarantees.filter((g) => {
    if (guarFilter === 'validated') return g.at.length > 0;
    if (guarFilter === 'unvalidated') return g.at.length === 0;
    return true;
  });
  const unvalidatedCount = plan.guarantees.length - plan.validatedCount;
  const valPct = plan.guarantees.length ? Math.round((plan.validatedCount / plan.guarantees.length) * 100) : 0;

  const openDecs = openDecisionsOf(plan);
  const decidedHighlights = decidedHighlightsOf(plan);
  const activeDecisions = plan.decisions.filter((d) => d.status !== 'dropped' && d.status !== 'replaced');
  const pendingTech = workshop.proposalsSending.filter((p) => p.kind === 'technical');
  const techProposalCount = plan.technicalProposals.length + pendingTech.length;

  const trimmed = search.trim();
  const needle = trimmed.toLowerCase();

  let shownDecisions: Row[] = [];
  if (needle) {
    shownDecisions = activeDecisions.filter((d) =>
      decisionMatches(d, needle, d.part ? plan.partById.get(d.part)?.part.title ?? '' : ''),
    );
  } else if (decFilter === 'open') {
    shownDecisions = openDecs;
  } else if (decFilter === 'decided') {
    shownDecisions = decidedHighlights;
  }

  // Ensure any deep-linked decision open in openRows stays visible even if outside curated highlights.
  if (!needle && decFilter !== 'proposed') {
    const shownKeys = new Set(shownDecisions.map((d) => d.key));
    for (const key of openRows) {
      if (shownKeys.has(key)) continue;
      const found = plan.decisions.find((d) => d.key === key);
      if (found) shownDecisions = [found, ...shownDecisions];
    }
  }

  return (
    <section aria-label="Technical overview">
      {/* Band 1: 4-card Architecture Stack */}
      <div className="ws-stack-grid">
        {ARCH_CARDS.map((card) => (
          <article key={card.eyebrow} className="ws-stack-card">
            <div className="ws-stack-eyebrow">{card.eyebrow}</div>
            <h2 className="ws-stack-head">{card.title}</h2>
            <p className="ws-stack-body">{card.body}</p>
          </article>
        ))}
      </div>

      {/* Band 2: Guarantees Ledger */}
      <section className="ws-sec" aria-label="Guarantees">
        <div className="ws-sec-head">
          <div className="ws-sec-left">
            <h2 className="ws-sec-h">Guarantees</h2>
            <div className="ws-bar-mini">
              <span>{plan.validatedCount} / {plan.guarantees.length} validated</span>
              <span className="ws-bar-track">
                <span className="ws-bar-fill-g" style={{ width: `${Math.max(plan.validatedCount ? 8 : 0, valPct)}%` }} />
              </span>
            </div>
          </div>
          <div className="ws-seg" role="group" aria-label="Filter guarantees">
            <button type="button" aria-pressed={guarFilter === 'validated'} onClick={() => onGuarFilter('validated')}>
              Validated ({plan.validatedCount})
            </button>
            <button type="button" aria-pressed={guarFilter === 'unvalidated'} onClick={() => onGuarFilter('unvalidated')}>
              Not yet ({unvalidatedCount})
            </button>
            <button type="button" aria-pressed={guarFilter === 'all'} onClick={() => onGuarFilter('all')}>
              All ({plan.guarantees.length})
            </button>
          </div>
        </div>

        {visibleGuarantees.length > 0 ? (
          <ul className="ws-ledger">
            {visibleGuarantees.map((g) => {
              const ok = g.at.length > 0;
              const partTitle = g.part ? plan.partById.get(g.part)?.part.title ?? g.part : 'Whole product';
              return (
                <li key={g.id} className={`ws-lrow${ok ? '' : ' is-unval'}`}>
                  <span className={`ws-chk ${ok ? 'is-ok' : 'is-no'}`} aria-label={ok ? 'Validated' : 'Not yet validated'}>
                    {ok ? '✓' : '○'}
                  </span>
                  <span className="ws-ltext">{g.says}</span>
                  <span className="ws-lmeta">
                    <span className="ws-meth-pill">{formatCheckMethod(g.check)}</span>
                    {ok ? (
                      <a
                        className="ws-code-pill"
                        href={`${repoUrl}/blob/main/${g.at[0]}`}
                        target="_blank"
                        rel="noopener noreferrer"
                        title={g.at[0]}
                      >
                        {fileLabel(g.at[0])} ↗
                      </a>
                    ) : (
                      <span>{partTitle}</span>
                    )}
                  </span>
                </li>
              );
            })}
          </ul>
        ) : (
          <p className="ws-empty">
            {guarFilter === 'validated' ? 'No guarantees validated in code yet.' : 'No guarantees in this list.'}
          </p>
        )}
      </section>

      {/* Band 3: Decisions & Technical Proposals */}
      <section className="ws-sec" aria-label="Decisions and technical proposals">
        <div className="ws-sec-head">
          <div className="ws-sec-left">
            <h2 className="ws-sec-h">Decisions &amp; proposals</h2>
            <span className="ws-hint">{activeDecisions.length} total in plan/ · search finds every one</span>
          </div>
          <button type="button" className="ws-btn-soft" onClick={() => onOpenPropose('technical')}>
            + Propose technical idea
          </button>
        </div>

        <div className="ws-dbar">
          <div className="ws-pills" role="group" aria-label="Filter decisions">
            <button
              type="button"
              className="ws-pill"
              aria-pressed={!needle && decFilter === 'open'}
              onClick={() => { onSearch(''); onDecFilter('open'); }}
            >
              Open for input ({openDecs.length})
            </button>
            <button
              type="button"
              className="ws-pill"
              aria-pressed={!needle && decFilter === 'decided'}
              onClick={() => { onSearch(''); onDecFilter('decided'); }}
            >
              Key decided ({decidedHighlights.length})
            </button>
            <button
              type="button"
              className="ws-pill"
              aria-pressed={!needle && decFilter === 'proposed'}
              onClick={() => { onSearch(''); onDecFilter('proposed'); }}
            >
              Proposed ({techProposalCount})
            </button>
          </div>

          <input
            type="search"
            className="ws-search-in"
            placeholder={`Search all ${activeDecisions.length} decisions…`}
            aria-label="Search all technical decisions"
            value={search}
            onChange={(event) => onSearch(event.target.value)}
          />
        </div>

        {!needle && decFilter === 'proposed' ? (
          <ProposalsList
            pending={pendingTech}
            rows={plan.technicalProposals}
            openRows={openRows}
            onToggleRow={onToggleRow}
            workshop={workshop}
            returnHash={returnHash}
            emptyText="No technical proposals yet. Propose an architecture idea, question, or guarantee above."
          />
        ) : shownDecisions.length > 0 ? (
          <ul className="ws-rows">
            {shownDecisions.map((row) => {
              const isOpen = openRows.has(row.key);
              const votes = workshop.voteCountOf(row);
              const partTitle = row.part ? plan.partById.get(row.part)?.part.title ?? row.part : 'Whole product';
              const isDecided = row.status === 'decided' || row.status === 'built';
              return (
                <li key={row.key} id={row.key} className={`ws-row-item${isOpen ? ' is-open' : ''}`}>
                  <button
                    type="button"
                    className="ws-row-btn"
                    aria-expanded={isOpen}
                    onClick={() => onToggleRow(row.key)}
                  >
                    <i className={`ws-pip ${isDecided ? 'decided' : 'open'}`} />
                    <span className="ws-dline">
                      <b>{row.headline ?? row.name}</b>
                      {row.summary ? <span> — {row.summary}</span> : null}
                    </span>
                    <span className="ws-row-end">
                      {votes ? <span className="ws-hint ws-votes"><UpMark />{votes}</span> : null}
                      <span className={`ws-tag${isDecided ? '' : ' is-open'}`}>
                        {isDecided ? 'Decided' : 'Open'}
                      </span>
                    </span>
                  </button>
                  {isOpen ? (
                    <div className="ws-row-panel">
                      <p className="ws-dec-asks">{row.name}</p>
                      {row.what ? <p className="ws-row-what">{row.what}</p> : null}
                      <div className="ws-row-meta">
                        {row.part ? (
                          <button type="button" className="ws-inline-link" onClick={() => onOpenPartOnMap(row.part!)}>
                            {partTitle} on map →
                          </button>
                        ) : (
                          <span>{partTitle}</span>
                        )}
                        {row.by === 'agents' ? <span>Decided by agents</span> : null}
                      </div>
                      <Thread
                        row={row}
                        workshop={workshop}
                        returnHash={returnHash}
                        placeholder="Weigh in on this decision…"
                        showPlanLink
                      />
                    </div>
                  ) : null}
                </li>
              );
            })}
          </ul>
        ) : (
          <p className="ws-empty">
            {needle ? `No decisions match “${trimmed}”.` : 'No decisions in this filter.'}
          </p>
        )}
      </section>
    </section>
  );
}
