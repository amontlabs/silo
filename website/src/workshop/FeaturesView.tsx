// Features view: release & status lens (Full product / Built / v0.1 / Proposed + search),
// 6 visual product pillars with progress & highlight drill-down, and community feature proposals.
import { FIRST_RELEASE, featureBadge, featurePip, pillarHighlights, relativeTime } from './plan';
import type { PillarGroup, Plan, ProposalKind, Row } from './plan';
import type { FeatureLens } from './routes';
import { Thread } from './Thread';
import type { PendingProposal, Workshop } from './useWorkshop';
import { UpMark } from './UpMark';

function sortFeatures(rows: Row[]): Row[] {
  const rank = (row: Row) => {
    if (row.status === 'built') return 0;
    if (row.status === 'building') return 1;
    if (row.release !== null) return 2;
    return 3;
  };
  return [...rows].sort((a, b) => rank(a) - rank(b) || (a.n ?? 0) - (b.n ?? 0));
}

function matchesSearch(row: Row, needle: string, partTitle: string): boolean {
  return row.name.toLowerCase().includes(needle)
    || (row.what?.toLowerCase().includes(needle) ?? false)
    || row.id.toLowerCase().includes(needle)
    || partTitle.toLowerCase().includes(needle)
    || (row.author?.toLowerCase().includes(needle) ?? false);
}

export function FeaturesView({
  plan,
  lens,
  pillarId,
  search,
  openRows,
  onLens,
  onPillar,
  onOpenFeature,
  onSearch,
  onToggleRow,
  onOpenPartOnMap,
  onOpenPropose,
  workshop,
  returnHash,
}: {
  plan: Plan;
  lens: FeatureLens;
  pillarId: string | null;
  search: string;
  openRows: ReadonlySet<string>;
  onLens: (lens: FeatureLens) => void;
  onPillar: (pillarId: string | null) => void;
  onOpenFeature: (pillarId: string, rowKey: string) => void;
  onSearch: (q: string) => void;
  onToggleRow: (key: string) => void;
  onOpenPartOnMap: (partId: string) => void;
  onOpenPropose: (kind: ProposalKind) => void;
  workshop: Workshop;
  returnHash: string;
}) {
  const trimmed = search.trim();
  const needle = trimmed.toLowerCase();
  const pendingProps = workshop.proposalsSending.filter((p) => p.kind === 'suggestion');
  const proposalCount = plan.featureProposals.length + pendingProps.length;
  const activePillar: PillarGroup | null = pillarId ? plan.pillars.find((p) => p.id === pillarId) ?? null : null;

  const searchMatches: Row[] = needle
    ? [
        ...sortFeatures(plan.activeFeatures).filter((f) => matchesSearch(f, needle, f.part ? plan.partById.get(f.part)?.part.title ?? '' : '')),
        ...plan.featureProposals.filter((p) => matchesSearch(p, needle, '')),
      ]
    : [];

  const v01Built = plan.v01Features.filter((f) => f.status === 'built').length;
  const v01Pct = plan.v01Features.length ? Math.round((v01Built / plan.v01Features.length) * 100) : 0;

  return (
    <section aria-label="Features">
      <div className="ws-lens-bar">
        <div className="ws-pills" role="group" aria-label="Feature lens">
          <button
            type="button"
            className="ws-pill"
            aria-pressed={!activePillar && !needle && lens === 'full'}
            onClick={() => { onSearch(''); onLens('full'); }}
          >
            Full product ({plan.activeFeatures.length})
          </button>
          <button
            type="button"
            className="ws-pill"
            aria-pressed={!activePillar && !needle && lens === 'built'}
            onClick={() => { onSearch(''); onLens('built'); }}
          >
            Built ({plan.builtFeatures.length})
          </button>
          <button
            type="button"
            className="ws-pill"
            aria-pressed={!activePillar && !needle && lens === 'v0.1'}
            onClick={() => { onSearch(''); onLens('v0.1'); }}
          >
            {FIRST_RELEASE} ({plan.v01Features.length})
          </button>
          <button
            type="button"
            className="ws-pill"
            aria-pressed={!activePillar && !needle && lens === 'proposed'}
            onClick={() => { onSearch(''); onLens('proposed'); }}
          >
            Proposed ({proposalCount})
          </button>
        </div>

        <input
          type="search"
          className="ws-search-in"
          placeholder="Search features…"
          aria-label="Search features"
          value={search}
          onChange={(event) => onSearch(event.target.value)}
        />
      </div>

      {needle ? (
        <>
          <div className="ws-rel-banner">
            <div>
              <h2 className="ws-rel-title">
                {searchMatches.length} {searchMatches.length === 1 ? 'match' : 'matches'} for “{trimmed}”
              </h2>
            </div>
            <button type="button" className="ws-btn-soft" onClick={() => onSearch('')}>
              Clear search
            </button>
          </div>
          {searchMatches.length > 0 ? (
            <FeatureRowList
              rows={searchMatches}
              plan={plan}
              openRows={openRows}
              onToggleRow={onToggleRow}
              onOpenPartOnMap={onOpenPartOnMap}
              workshop={workshop}
              returnHash={returnHash}
            />
          ) : (
            <p className="ws-empty">No features match “{trimmed}”.</p>
          )}
        </>
      ) : activePillar ? (
        <>
          <div className="ws-rel-banner">
            <div>
              <button type="button" className="ws-btn-ghost" onClick={() => onPillar(null)}>
                ← All {plan.pillars.length} product pillars
              </button>
              <h2 className="ws-rel-title">{activePillar.title}</h2>
              <p className="ws-rel-sub">{activePillar.desc}</p>
            </div>
            <div className="ws-bar-mini">
              <span>{activePillar.built} / {activePillar.total} built</span>
              <span className="ws-bar-track">
                <span
                  className="ws-bar-fill-a"
                  style={{ width: `${activePillar.total ? Math.max(activePillar.built ? 8 : 0, Math.round((activePillar.built / activePillar.total) * 100)) : 0}%` }}
                />
              </span>
            </div>
          </div>
          <FeatureRowList
            rows={sortFeatures(activePillar.features)}
            plan={plan}
            openRows={openRows}
            onToggleRow={onToggleRow}
            onOpenPartOnMap={onOpenPartOnMap}
            workshop={workshop}
            returnHash={returnHash}
          />
        </>
      ) : lens === 'built' ? (
        <>
          <div className="ws-rel-banner">
            <div>
              <h2 className="ws-rel-title">Built in main</h2>
              <p className="ws-rel-sub">
                {plan.builtFeatures.length} of {plan.activeFeatures.length} planned capabilities built so far.
              </p>
            </div>
          </div>
          {plan.builtFeatures.length > 0 ? (
            <FeatureRowList
              rows={sortFeatures(plan.builtFeatures)}
              plan={plan}
              openRows={openRows}
              onToggleRow={onToggleRow}
              onOpenPartOnMap={onOpenPartOnMap}
              workshop={workshop}
              returnHash={returnHash}
            />
          ) : (
            <p className="ws-empty">No features are marked built yet.</p>
          )}
        </>
      ) : lens === 'v0.1' ? (
        <>
          <div className="ws-rel-banner">
            <div>
              <h2 className="ws-rel-title">{FIRST_RELEASE} · First release</h2>
              <p className="ws-rel-sub">
                Linux and macOS computers on a Mac, outside network limits, wire-only secret swaps, automatic checkpoints, and the Mac app. Later releases (v0.2, v0.3…) appear here as they ship.
              </p>
            </div>
            <div className="ws-bar-mini">
              <span>{v01Built} / {plan.v01Features.length} built</span>
              <span className="ws-bar-track">
                <span className="ws-bar-fill-a" style={{ width: `${Math.max(v01Built ? 8 : 0, v01Pct)}%` }} />
              </span>
            </div>
          </div>
          <FeatureRowList
            rows={sortFeatures(plan.v01Features)}
            plan={plan}
            openRows={openRows}
            onToggleRow={onToggleRow}
            onOpenPartOnMap={onOpenPartOnMap}
            workshop={workshop}
            returnHash={returnHash}
          />
        </>
      ) : lens === 'proposed' ? (
        <>
          <div className="ws-rel-banner">
            <div>
              <h2 className="ws-rel-title">Proposed by people</h2>
              <p className="ws-rel-sub">
                Feature proposals opened as <code>workshop:suggestion</code> GitHub issues. Upvote or comment to help shape what gets built.
              </p>
            </div>
            <button type="button" className="ws-btn-primary" onClick={() => onOpenPropose('suggestion')}>
              + Propose a feature
            </button>
          </div>
          <ProposalsList
            pending={pendingProps}
            rows={plan.featureProposals}
            openRows={openRows}
            onToggleRow={onToggleRow}
            workshop={workshop}
            returnHash={returnHash}
            emptyText="No feature proposals yet."
          />
        </>
      ) : (
        <>
          <div className="ws-pillars">
            {plan.pillars.map((pil) => {
              const highlights = pillarHighlights(pil);
              const pct = pil.total ? Math.round((pil.built / pil.total) * 100) : 0;
              const partNames = pil.parts
                .map((id) => plan.partById.get(id)?.part.title)
                .filter((title): title is string => Boolean(title))
                .join(' · ');
              return (
                <article key={pil.id} className={`ws-pillar${pil.built > 0 || pil.building > 0 ? ' has-built' : ''}`}>
                  <div className="ws-p-top">
                    <h2 className="ws-p-title">{pil.title}</h2>
                    <span className={`ws-p-count${pil.built > 0 ? ' is-hot' : ''}`}>
                      {pil.built > 0 ? `${pil.built} / ${pil.total} built` : `${pil.total} capabilities`}
                    </span>
                  </div>
                  <p className="ws-p-desc">{pil.desc}</p>
                  <div className="ws-p-bar" aria-hidden="true">
                    <div className="ws-p-bar-fill" style={{ width: `${pil.built > 0 ? Math.max(8, pct) : 0}%` }} />
                  </div>
                  <div className="ws-p-list">
                    {highlights.map((feat) => {
                      const votes = workshop.voteCountOf(feat);
                      const isBuilt = feat.status === 'built';
                      return (
                        <button
                          key={feat.id}
                          type="button"
                          className="ws-pf"
                          onClick={() => onOpenFeature(pil.id, feat.key)}
                        >
                          <i className={`ws-pip ${featurePip(feat)}`} />
                          <span className="ws-pf-nm">{feat.name}</span>
                          <span className={`ws-pf-tag${isBuilt ? ' is-built' : ''}`}>
                            {isBuilt ? 'Built' : votes ? <><UpMark />{votes}</> : ''}
                          </span>
                        </button>
                      );
                    })}
                  </div>
                  <div className="ws-p-foot">
                    <span>{partNames}</span>
                    <button type="button" className="ws-p-more" onClick={() => onPillar(pil.id)}>
                      All {pil.total} →
                    </button>
                  </div>
                </article>
              );
            })}
          </div>

          <section className="ws-sec" aria-label="Proposed by people">
            <div className="ws-sec-head">
              <div className="ws-sec-left">
                <h2 className="ws-sec-h">Proposed by people</h2>
                <span className="ws-hint">{proposalCount} open on GitHub</span>
              </div>
              <button type="button" className="ws-btn-soft" onClick={() => onOpenPropose('suggestion')}>
                + Propose a feature
              </button>
            </div>
            <ProposalsList
              pending={pendingProps}
              rows={plan.featureProposals}
              openRows={openRows}
              onToggleRow={onToggleRow}
              workshop={workshop}
              returnHash={returnHash}
              emptyText="No feature proposals yet. Open one above to start a thread on GitHub."
            />
          </section>
        </>
      )}
    </section>
  );
}

function FeatureRowList({
  rows,
  plan,
  openRows,
  onToggleRow,
  onOpenPartOnMap,
  workshop,
  returnHash,
}: {
  rows: Row[];
  plan: Plan;
  openRows: ReadonlySet<string>;
  onToggleRow: (key: string) => void;
  onOpenPartOnMap: (partId: string) => void;
  workshop: Workshop;
  returnHash: string;
}) {
  return (
    <ul className="ws-rows">
      {rows.map((row) => {
        const isOpen = openRows.has(row.key);
        const votes = workshop.voteCountOf(row);
        const partTitle = row.part ? plan.partById.get(row.part)?.part.title ?? row.part : null;
        const isProposal = row.kind !== 'entry';
        return (
          <li key={row.key} id={row.key} className={`ws-row-item${isOpen ? ' is-open' : ''}`}>
            <button
              type="button"
              className="ws-row-btn"
              aria-expanded={isOpen}
              onClick={() => onToggleRow(row.key)}
            >
              <i className={`ws-pip ${isProposal ? 'open' : featurePip(row)}`} />
              <span className="ws-dline">
                <b>{row.name}</b>
                {isProposal && row.author ? <span> — by {row.author}</span> : partTitle ? <span> — {partTitle}</span> : null}
              </span>
              <span className="ws-row-end">
                {votes ? <span className="ws-hint ws-votes"><UpMark />{votes}</span> : null}
                <span className={`ws-tag${row.status === 'built' ? ' is-built' : row.release || isProposal ? ' is-open' : ''}`}>
                  {isProposal ? 'Proposed' : featureBadge(row)}
                </span>
              </span>
            </button>
            {isOpen ? (
              <div className="ws-row-panel">
                {row.what ? <p className="ws-row-what">{row.what}</p> : null}
                <div className="ws-row-meta">
                  {row.part && partTitle ? (
                    <button type="button" className="ws-inline-link" onClick={() => onOpenPartOnMap(row.part!)}>
                      {partTitle} on map →
                    </button>
                  ) : null}
                  {row.status === 'built' && row.built ? <span>Built {row.built}</span> : null}
                  {row.author ? <span>Proposed by {row.author}{row.date ? ` · ${relativeTime(row.date)}` : ''}</span> : null}
                </div>
                <Thread
                  row={row}
                  workshop={workshop}
                  returnHash={returnHash}
                  placeholder={isProposal ? 'Add a comment on this proposal…' : 'Add a comment on this feature…'}
                  showPlanLink={!isProposal}
                />
              </div>
            ) : null}
          </li>
        );
      })}
    </ul>
  );
}

export function ProposalsList({
  pending,
  rows,
  openRows,
  onToggleRow,
  workshop,
  returnHash,
  emptyText,
}: {
  pending: PendingProposal[];
  rows: Row[];
  openRows: ReadonlySet<string>;
  onToggleRow: (key: string) => void;
  workshop: Workshop;
  returnHash: string;
  emptyText: string;
}) {
  if (pending.length === 0 && rows.length === 0) {
    return <p className="ws-empty">{emptyText}</p>;
  }
  return (
    <ul className="ws-rows">
      {pending.map((item) => (
        <li key={`sending-${item.id}`} className="ws-row-item is-sending">
          <div className="ws-row-btn">
            <i className="ws-pip open" />
            <span className="ws-dline">
              <b>{item.title}</b> <span>— by {item.author}</span>
            </span>
            <span className="ws-tag is-open">Sending…</span>
          </div>
        </li>
      ))}
      {rows.map((row) => {
        const isOpen = openRows.has(row.key);
        const votes = workshop.voteCountOf(row);
        return (
          <li key={row.key} id={row.key} className={`ws-row-item${isOpen ? ' is-open' : ''}`}>
            <button
              type="button"
              className="ws-row-btn"
              aria-expanded={isOpen}
              onClick={() => onToggleRow(row.key)}
            >
              <i className={`ws-pip ${row.status === 'built' ? 'built' : 'open'}`} />
              <span className="ws-dline">
                <b>{row.name}</b>
                {row.author ? <span> — by {row.author}{row.date ? ` · ${relativeTime(row.date)}` : ''}</span> : null}
              </span>
              <span className="ws-row-end">
                {votes ? <span className="ws-hint ws-votes"><UpMark />{votes}</span> : null}
                {row.comments ? <span className="ws-hint">💬 {row.comments}</span> : null}
                <span className={`ws-tag${row.status === 'built' ? ' is-built' : ' is-open'}`}>
                  {row.status === 'built' ? 'Built' : row.status === 'dropped' ? 'Declined' : 'Proposed'}
                </span>
              </span>
            </button>
            {isOpen ? (
              <div className="ws-row-panel">
                <Thread
                  row={row}
                  workshop={workshop}
                  returnHash={returnHash}
                  placeholder="Add a comment on this proposal…"
                />
              </div>
            ) : null}
          </li>
        );
      })}
    </ul>
  );
}
