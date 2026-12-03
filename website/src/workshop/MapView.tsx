// Planar spatial architecture map (OUTSIDE · YOUR MAC -> INSIDE · ISOLATED VMs -> THE BOUNDARY -> WORLD)
// plus Verification bedrock and inline contextual part inspector directly underneath.
import type { KeyboardEvent } from 'react';
import { MAP_ROLES } from './map';
import { featureBadge, featurePip, partInspectorFeatures } from './plan';
import type { PartSummary, Plan, ProposalKind, Row } from './plan';
import { Thread } from './Thread';
import type { Workshop } from './useWorkshop';
import { UpMark } from './UpMark';

function nodeStat(part: PartSummary | undefined): string {
  if (!part) return '';
  if (part.building > 0) return `◐ ${part.built} / ${part.total} built`;
  if (part.built > 0) return `● ${part.built} / ${part.total} built`;
  return `${part.total} ${part.total === 1 ? 'capability' : 'capabilities'}`;
}

function barWidth(part: PartSummary | undefined, maxW: number): number {
  if (!part || part.total === 0 || part.built === 0) return 0;
  return Math.max(18, Math.round((part.built / part.total) * maxW));
}

function onNodeKey(event: KeyboardEvent, action: () => void) {
  if (event.key === 'Enter' || event.key === ' ') {
    event.preventDefault();
    action();
  }
}

export function MapView({
  plan,
  selectedPart,
  inspFeature,
  onSelectPart,
  onSelectFeature,
  onOpenTechnical,
  onOpenPillarForPart,
  onOpenPropose,
  workshop,
  returnHash,
}: {
  plan: Plan;
  selectedPart: string;
  inspFeature: string | null;
  onSelectPart: (partId: string, focusFeature?: string | null) => void;
  onSelectFeature: (featureId: string | null) => void;
  onOpenTechnical: () => void;
  onOpenPillarForPart: (partId: string) => void;
  onOpenPropose: (kind: ProposalKind) => void;
  workshop: Workshop;
  returnHash: string;
}) {
  const sel = plan.partById.get(selectedPart) ?? plan.parts[0];
  const inspFeats: Row[] = sel ? partInspectorFeatures(sel) : [];
  const openFeat = inspFeature ? plan.features.find((f) => f.id === inspFeature) ?? null : null;

  const p = (id: string) => plan.partById.get(id);
  const nodeClass = (id: string, extra = '') => {
    const part = p(id);
    const built = part && (part.built > 0 || part.building > 0) ? ' is-built' : '';
    const active = selectedPart === id ? ' is-sel' : '';
    return `ws-node${extra ? ` ${extra}` : ''}${built}${active}`;
  };

  const valRatio = plan.guarantees.length ? Math.round((plan.validatedCount / plan.guarantees.length) * 110) : 0;
  const valWidth = plan.validatedCount > 0 ? Math.max(12, valRatio) : 0;

  return (
    <section className="ws-map-card" aria-label="Silo architecture map">
      {plan.hasMap ? (
        <div className="ws-map-diagram">
          <div className="ws-map-top">
            <div className="ws-map-legend">
              <span className="ws-leg"><i className="ws-leg-dot built" />Built</span>
              <span className="ws-leg"><i className="ws-leg-dot next" />Next (v0.1)</span>
              <span className="ws-leg"><i className="ws-leg-dot plan" />Full vision</span>
              <span className="ws-leg"><i className="ws-leg-tick" />Validated</span>
            </div>
            <div className="ws-map-legend">
              <span className="ws-leg"><i className="ws-leg-rail fact" />Fact</span>
              <span className="ws-leg"><i className="ws-leg-rail report" />Report</span>
              <span className="ws-leg"><i className="ws-leg-opinion" />Opinion</span>
            </div>
          </div>

          <svg className="ws-map-svg" viewBox="0 0 980 464" role="img" aria-label="Silo spatial architecture map">
            <defs>
              <pattern id="ws-field" width="14" height="14" patternUnits="userSpaceOnUse">
                <circle className="z-dot" cx="7" cy="7" r="0.9" />
              </pattern>
            </defs>

            {/* OUTSIDE · YOUR MAC: the calm field of points Silo's own parts sit on */}
            <rect className="z-field" x="10" y="44" width="392" height="348" />
            <text className="z-tag" x="24" y="30">outside · your Mac</text>

            {/* INSIDE: one membrane, doubled once Silo holds it */}
            <rect className="z-vm-2" x="414" y="44" width="234" height="314" rx="40" />
            <rect className="z-vm" x="420" y="50" width="222" height="302" rx="34" />
            <text className="z-tag" x="531" y="30" textAnchor="middle">inside · computers</text>

            {/* THE BOUNDARY: two rails; Silo's control sits on them where calls cross */}
            <path className="z-rail" d="M664 44 V358" />
            <path className="z-rail" d="M818 44 V358" />
            <text className="z-tag z-tag-hot" x="741" y="30" textAnchor="middle">the boundary</text>

            {/* WORLD */}
            <text className="z-tag" x="834" y="30">world</text>
            <rect className="ext-box" x="834" y="64" width="136" height="46" rx="3" />
            <text className="ext-t" x="844" y="84">Model providers</text>
            <text className="ext-s" x="844" y="100">Claude · OpenAI</text>
            <rect className="ext-box" x="834" y="148" width="136" height="46" rx="3" />
            <text className="ext-t" x="844" y="168">The internet</text>
            <text className="ext-s" x="844" y="184">Allowed hosts</text>
            <g
              className="ws-node"
              role="button"
              tabIndex={0}
              aria-label="Scale out: Linux servers, team hosts, cloud, and phone alerts"
              onClick={() => onSelectPart('computers', 'teams')}
              onKeyDown={(e) => onNodeKey(e, () => onSelectPart('computers', 'teams'))}
            >
              <rect className="nbox is-later" x="834" y="268" width="136" height="84" rx="3" />
              <text className="ext-t" x="844" y="290">Scale out</text>
              <text className="ext-s" x="844" y="307">Linux servers</text>
              <text className="ext-s" x="844" y="323">Team hosts · Cloud</text>
              <text className="ext-s" x="844" y="339">Phone alerts</text>
            </g>

            {/* WIRES: what runs where, what crosses the boundary, and how facts, reports and opinions travel */}
            <path className="w-line" d="M192 106 H212" /><polygon className="w-arr" points="216,106 209,102 209,110" />
            <path className="w-line" d="M382 106 H426" /><polygon className="w-arr" points="430,106 423,102 423,110" />
            <text className="w-lbl" x="398" y="124" textAnchor="middle">runs</text>
            <path className="w-line" d="M628 90 H672" /><polygon className="w-arr" points="676,90 669,86 669,94" />
            <path className="w-line" d="M628 172 H672" /><polygon className="w-arr" points="676,172 669,168 669,176" />
            <circle className="w-ctrl" cx="664" cy="90" r="4.5" />
            <circle className="w-ctrl" cx="664" cy="172" r="4.5" />
            <path className="w-line" d="M806 87 H830" /><polygon className="w-arr" points="834,87 827,83 827,91" />
            <path className="w-line" d="M806 172 H830" /><polygon className="w-arr" points="834,172 827,168 827,176" />
            {/* facts: seen at the boundary, solid, into the record */}
            <path className="w-fact" d="M718 226 V370 H392 V258 H386" /><polygon className="w-arr-fact" points="382,258 389,254 389,262" />
            <text className="w-lbl w-lbl-fact" x="710" y="362" textAnchor="end">facts</text>
            {/* reports: told from inside, dotted, unverified */}
            <path className="w-report" d="M430 186 H404 V240 H388" /><polygon className="w-arr" points="384,240 391,236 391,244" />
            <text className="w-lbl" x="398" y="182" textAnchor="end">reports</text>
            <path className="w-line" d="M336 364 V382 H752 V230" /><polygon className="w-arr" points="752,226 748,233 756,233" />
            <text className="w-lbl" x="759" y="300">enforces</text>
            <path className="w-line" d="M216 258 H196" /><polygon className="w-arr" points="192,258 199,254 199,262" />
            <path className="w-line" d="M299 294 V306" /><polygon className="w-arr" points="299,310 295,303 303,303" />
            {/* opinions: kept apart, they reach only precautions and bypass the engine */}
            <path className="w-opinion" d="M108 294 V338 H212" /><polygon className="w-arr-opinion" points="216,338 209,334 209,342" />
            <path className="w-line" d="M242 224 V170 H204 V132 H196" /><polygon className="w-arr" points="192,132 199,128 199,136" />

            {/* NODES: OUTSIDE */}
            <g className={nodeClass('views')} data-part="views" role="button" tabIndex={0} aria-pressed={selectedPart === 'views'} onClick={() => onSelectPart('views')} onKeyDown={(e) => onNodeKey(e, () => onSelectPart('views'))}>
              <rect className="nbox" x="24" y="64" width="168" height="86" rx="3" />
              <text className="n-title" x="36" y="87">What you see</text>
              <text className="n-role" x="36" y="105">{MAP_ROLES.views}</text>
              <rect className="n-bar-bg" x="36" y="119" width="144" height="4" rx="2" />
              {barWidth(p('views'), 144) > 0 ? <rect className="n-bar-fg" x="36" y="119" width={barWidth(p('views'), 144)} height="4" rx="2" /> : null}
              <text className="n-stat" x="36" y="138">{p('views')?.built ?? 0} / {p('views')?.total ?? 0} built</text>
            </g>

            <g className={nodeClass('engine')} data-part="engine" role="button" tabIndex={0} aria-pressed={selectedPart === 'engine'} onClick={() => onSelectPart('engine')} onKeyDown={(e) => onNodeKey(e, () => onSelectPart('engine'))}>
              <rect className="nbox" x="216" y="64" width="166" height="86" rx="3" />
              <text className="n-title" x="228" y="87">The engine</text>
              <text className="n-role" x="228" y="105">{MAP_ROLES.engine}</text>
              <rect className="n-bar-bg" x="228" y="119" width="142" height="4" rx="2" />
              {barWidth(p('engine'), 142) > 0 ? <rect className="n-bar-fg" x="228" y="119" width={barWidth(p('engine'), 142)} height="4" rx="2" /> : null}
              <text className="n-stat" x="228" y="138">{nodeStat(p('engine'))}</text>
            </g>

            <g className={nodeClass('extensions')} data-part="extensions" role="button" tabIndex={0} aria-pressed={selectedPart === 'extensions'} onClick={() => onSelectPart('extensions')} onKeyDown={(e) => onNodeKey(e, () => onSelectPart('extensions'))}>
              <rect className="nbox" x="24" y="160" width="168" height="54" rx="3" />
              <text className="n-title" x="36" y="182">Extensions</text>
              <text className="n-role" x="36" y="200">{MAP_ROLES.extensions}</text>
            </g>

            <g className={nodeClass('opinions')} data-part="opinions" role="button" tabIndex={0} aria-pressed={selectedPart === 'opinions'} onClick={() => onSelectPart('opinions')} onKeyDown={(e) => onNodeKey(e, () => onSelectPart('opinions'))}>
              <rect className="nbox" x="24" y="224" width="168" height="70" rx="3" />
              <path className="w-mark-opinion" d="M176 236 182 242 176 248 170 242Z" />
              <text className="n-title" x="36" y="247">Opinions</text>
              <text className="n-role" x="36" y="265">{MAP_ROLES.opinions}</text>
              <text className="n-stat" x="36" y="283">{nodeStat(p('opinions'))}</text>
            </g>

            <g className={nodeClass('record')} data-part="record" role="button" tabIndex={0} aria-pressed={selectedPart === 'record'} onClick={() => onSelectPart('record')} onKeyDown={(e) => onNodeKey(e, () => onSelectPart('record'))}>
              <rect className="nbox" x="216" y="224" width="166" height="70" rx="3" />
              <text className="n-title" x="228" y="247">The record</text>
              <text className="n-role" x="228" y="265">{MAP_ROLES.record}</text>
              <text className="n-stat" x="228" y="283">{nodeStat(p('record'))}</text>
            </g>

            <g className={nodeClass('rules')} data-part="rules" role="button" tabIndex={0} aria-pressed={selectedPart === 'rules'} onClick={() => onSelectPart('rules')} onKeyDown={(e) => onNodeKey(e, () => onSelectPart('rules'))}>
              <rect className="nbox" x="216" y="310" width="166" height="54" rx="3" />
              <text className="n-title" x="228" y="332">Rules &amp; precautions</text>
              <text className="n-role" x="228" y="350">{MAP_ROLES.rules}</text>
            </g>

            {/* NODES: INSIDE */}
            <g className={nodeClass('computers')} data-part="computers" role="button" tabIndex={0} aria-pressed={selectedPart === 'computers'} onClick={() => onSelectPart('computers')} onKeyDown={(e) => onNodeKey(e, () => onSelectPart('computers'))}>
              <rect className="nbox" x="430" y="64" width="198" height="140" rx="3" />
              <text className="n-title" x="442" y="86">Computers</text>
              <text className="n-role" x="442" y="104">{MAP_ROLES.computers}</text>
              <text className="n-stat" x="442" y="194">{nodeStat(p('computers'))}</text>
            </g>
            <g className={nodeClass('agent-programs')} data-part="agent-programs" role="button" tabIndex={0} aria-pressed={selectedPart === 'agent-programs'} onClick={() => onSelectPart('agent-programs')} onKeyDown={(e) => onNodeKey(e, () => onSelectPart('agent-programs'))}>
              <rect className="nbox" x="438" y="116" width="182" height="58" rx="3" />
              <text className="n-title n-title-sm" x="448" y="136">Agent programs</text>
              <text className="n-role n-role-sm" x="448" y="152">{MAP_ROLES['agent-programs']}</text>
              <text className="n-stat n-stat-sm" x="448" y="167">{nodeStat(p('agent-programs'))}</text>
            </g>

            <g className={nodeClass('going-back')} data-part="going-back" role="button" tabIndex={0} aria-pressed={selectedPart === 'going-back'} onClick={() => onSelectPart('going-back')} onKeyDown={(e) => onNodeKey(e, () => onSelectPart('going-back'))}>
              <rect className="nbox" x="430" y="218" width="198" height="58" rx="3" />
              <text className="n-title" x="442" y="239">Going back</text>
              <text className="n-role" x="442" y="256">{MAP_ROLES['going-back']}</text>
              <text className="n-stat" x="442" y="270">{nodeStat(p('going-back'))}</text>
            </g>

            <g className={nodeClass('recipes')} data-part="recipes" role="button" tabIndex={0} aria-pressed={selectedPart === 'recipes'} onClick={() => onSelectPart('recipes')} onKeyDown={(e) => onNodeKey(e, () => onSelectPart('recipes'))}>
              <rect className="nbox" x="430" y="288" width="198" height="54" rx="3" />
              <text className="n-title" x="442" y="310">Recipes &amp; tasks</text>
              <text className="n-role" x="442" y="328">{MAP_ROLES.recipes}</text>
            </g>

            {/* NODES: BOUNDARY */}
            <g className={nodeClass('traffic', 'is-bound')} data-part="traffic" role="button" tabIndex={0} aria-pressed={selectedPart === 'traffic'} onClick={() => onSelectPart('traffic')} onKeyDown={(e) => onNodeKey(e, () => onSelectPart('traffic'))}>
              <rect className="nbox" x="676" y="64" width="130" height="62" rx="3" />
              <text className="n-title" x="687" y="86">Model traffic</text>
              <text className="n-role" x="687" y="103">{MAP_ROLES.traffic}</text>
              <text className="n-stat" x="687" y="118">{nodeStat(p('traffic'))}</text>
            </g>

            <g className={nodeClass('boundary', 'is-bound')} data-part="boundary" role="button" tabIndex={0} aria-pressed={selectedPart === 'boundary'} onClick={() => onSelectPart('boundary')} onKeyDown={(e) => onNodeKey(e, () => onSelectPart('boundary'))}>
              <rect className="nbox" x="676" y="142" width="130" height="84" rx="3" />
              <text className="n-title" x="687" y="165">The boundary</text>
              <text className="n-role" x="687" y="183">Network policy</text>
              <text className="n-role" x="687" y="197">Wire secret swap</text>
              <text className="n-stat" x="687" y="216">{nodeStat(p('boundary'))}</text>
            </g>

            {/* BOTTOM BEDROCK: VERIFICATION */}
            <g className="ws-node is-check" data-part="checking" role="button" tabIndex={0} aria-label="Open Technical view to inspect validated guarantees" onClick={onOpenTechnical} onKeyDown={(e) => onNodeKey(e, onOpenTechnical)}>
              <rect className="nbox" x="10" y="404" width="960" height="50" rx="3" />
              <text className="n-title" x="26" y="434">Verification bedrock</text>
              <text className="n-role" x="192" y="434">TLA+ models · Zig fault simulator · OOM &amp; fuzz · Hostile tests</text>
              <rect className="n-bar-bg" x="622" y="427" width="110" height="5" rx="2.5" />
              {valWidth > 0 ? <rect className="n-bar-ok" x="622" y="427" width={valWidth} height="5" rx="2.5" /> : null}
              <text className="n-stat" x="954" y="434" textAnchor="end">{plan.validatedCount} / {plan.guarantees.length} validated in code</text>
            </g>
          </svg>
        </div>
      ) : null}

      {/* Mobile card stack (or primary selector for non-Silo fixture plans) */}
      <div className={`ws-mobile-parts${plan.hasMap ? '' : ' is-always'}`}>
        {plan.parts.map((item) => {
          const isChecking = item.part.id === 'checking';
          const isBuilt = item.built > 0 || item.building > 0;
          const isSel = selectedPart === item.part.id;
          return (
            <button
              key={item.part.id}
              type="button"
              data-part={item.part.id}
              className={`ws-mp-card${isBuilt ? ' is-built' : isChecking ? ' is-check' : ''}${isSel ? ' is-sel' : ''}`}
              aria-pressed={isSel}
              onClick={() => (isChecking ? onOpenTechnical() : onSelectPart(item.part.id))}
            >
              <div>
                <b>{item.part.title}</b>
                <div className="ws-hint">{MAP_ROLES[item.part.id] ?? item.part.line}</div>
              </div>
              <span className={`ws-tag${isBuilt ? ' is-built' : ''}`}>
                {isBuilt
                  ? `${item.built}/${item.total} built`
                  : isChecking
                    ? `${plan.validatedCount}/${plan.guarantees.length} validated`
                    : `${item.total}`}
              </span>
            </button>
          );
        })}
      </div>

      {sel ? (
        <PartInspector
          part={sel}
          features={inspFeats}
          openFeature={openFeat}
          onSelectFeature={onSelectFeature}
          onOpenTechnical={onOpenTechnical}
          onOpenPillarForPart={onOpenPillarForPart}
          onOpenPropose={onOpenPropose}
          workshop={workshop}
          returnHash={returnHash}
        />
      ) : null}
    </section>
  );
}

function PartInspector({
  part,
  features,
  openFeature,
  onSelectFeature,
  onOpenTechnical,
  onOpenPillarForPart,
  onOpenPropose,
  workshop,
  returnHash,
}: {
  part: PartSummary;
  features: Row[];
  openFeature: Row | null;
  onSelectFeature: (id: string | null) => void;
  onOpenTechnical: () => void;
  onOpenPillarForPart: (partId: string) => void;
  onOpenPropose: (kind: ProposalKind) => void;
  workshop: Workshop;
  returnHash: string;
}) {
  return (
    <div className="ws-inspector" aria-live="polite">
      <div className="ws-insp-head">
        <div>
          <h2 className="ws-insp-title">{part.part.title}</h2>
          <p className="ws-insp-line">{part.part.line}</p>
        </div>
        <div className="ws-insp-actions">
          {part.guarantees > 0 ? (
            <button type="button" className="ws-btn-ghost" onClick={onOpenTechnical}>
              {part.guarantees} {part.guarantees === 1 ? 'guarantee' : 'guarantees'} →
            </button>
          ) : null}
          <button type="button" className="ws-btn-soft" onClick={() => onOpenPropose('suggestion')}>
            + Propose
          </button>
        </div>
      </div>

      {features.length > 0 ? (
        <div className="ws-insp-grid">
          {features.map((feat) => {
            const votes = workshop.voteCountOf(feat);
            const isOpen = openFeature?.id === feat.id;
            const isBuilt = feat.status === 'built';
            return (
              <button
                key={feat.id}
                type="button"
                className={`ws-insp-item${isOpen ? ' is-open' : ''}`}
                aria-expanded={isOpen}
                onClick={() => onSelectFeature(isOpen ? null : feat.id)}
              >
                <i className={`ws-pip ${featurePip(feat)}`} />
                <span className="ws-insp-nm">{feat.name}</span>
                <span className={`ws-insp-meta${isBuilt ? ' is-built' : ''}`}>
                  {isBuilt ? 'Built' : votes ? <><UpMark />{votes}</> : featureBadge(feat)}
                </span>
              </button>
            );
          })}
        </div>
      ) : (
        <p className="ws-hint">No planned features in this part yet.</p>
      )}

      {features.length < part.total ? (
        <div className="ws-insp-foot">
          <span>Showing {features.length} flagship of {part.total} capabilities in {part.part.title}</span>
          <button type="button" className="ws-p-more" onClick={() => onOpenPillarForPart(part.part.id)}>
            View all in Features →
          </button>
        </div>
      ) : null}

      {openFeature && openFeature.part === part.part.id ? (
        <div className="ws-insp-detail">
          <div className="ws-insp-detail-hd">
            <b>{openFeature.name}</b>
            <span className={`ws-tag${openFeature.status === 'built' ? ' is-built' : openFeature.release ? ' is-open' : ''}`}>
              {openFeature.status === 'built' && openFeature.built
                ? `Built · ${openFeature.built}`
                : openFeature.release
                  ? `Target ${openFeature.release}`
                  : 'Full vision'}
            </span>
          </div>
          {openFeature.what ? <p className="ws-row-what">{openFeature.what}</p> : null}
          <Thread
            row={openFeature}
            workshop={workshop}
            returnHash={returnHash}
            placeholder="Add a comment on this feature…"
            showPlanLink
          />
        </div>
      ) : null}
    </div>
  );
}
