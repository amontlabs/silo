// Silo Workshop: public showcase of the architecture map, full product capabilities,
// technical guarantees & decisions, and community proposals backed by GitHub issues.
import { useCallback, useEffect, useMemo, useState } from 'react';
import { createPortal } from 'react-dom';
import { repoAddress } from '../../../tools/workshop/model/index.js';
import { loginUrl } from './api';
import type { Me } from './api';
import { FeaturesView } from './FeaturesView';
import { MapView } from './MapView';
import { buildPlan, FIRST_RELEASE } from './plan';
import type { BuildData, Notes, ProposalKind } from './plan';
import { ProposeSheet } from './ProposeSheet';
import { defaultRoute, parseRoute, toHash } from './routes';
import type { DecisionFilter, FeatureLens, RouteState, Tab } from './routes';
import { TechnicalView } from './TechnicalView';
import type { GuaranteeFilter } from './TechnicalView';
import { useWorkshop } from './useWorkshop';

export interface AppProps {
  data: BuildData;
  /** Lazy-loaded notes chunk (`virtual:workshop-notes`). */
  loadNotes?: () => Promise<Notes>;
  /**
   * Element in the site header that holds sign-in / signed-in login;
   * `false` during build-time prerender (prerender.tsx renders Account into the header separately).
   */
  accountSlot?: Element | null | false;
}

const ACCOUNT_WIDTH = 'silo-workshop-account-width';
const noNotes = () => Promise.resolve({});

export function Account({
  me,
  signIn,
  onSignOut,
}: {
  me: Me | null | undefined;
  signIn: string;
  onSignOut?: () => void;
}) {
  if (me === undefined) return <span key="placeholder" className="ws-ph ws-ph-account" aria-hidden="true" />;
  if (me) {
    return (
      <span key="account" className="ws-account">
        <span className="ws-login" title={me.login}>{me.login}</span>
        <button type="button" className="ws-link" onClick={onSignOut}>Sign out</button>
      </span>
    );
  }
  return (
    <span key="signin" className="ws-signin-wrap">
      <a className="button small" href={signIn}>
        <span>Sign in<span className="ws-wide"> with GitHub</span></span>
      </a>
    </span>
  );
}

export function App({ data, loadNotes = noNotes, accountSlot }: AppProps) {
  const [route, setRoute] = useState<RouteState>(() => {
    const initialPlan = buildPlan(data, null);
    if (typeof window === 'undefined') return defaultRoute(initialPlan);
    return parseRoute(window.location.hash, initialPlan);
  });

  const [openRows, setOpenRows] = useState<ReadonlySet<string>>(() =>
    route.openKey ? new Set([route.openKey]) : new Set(),
  );
  const [proposeOpen, setProposeOpen] = useState(false);
  const [proposeKind, setProposeKind] = useState<ProposalKind>('suggestion');
  const [featSearch, setFeatSearch] = useState('');
  const [techSearch, setTechSearch] = useState('');
  const [guarFilter, setGuarFilter] = useState<GuaranteeFilter>(() =>
    data.properties.some((p) => p.at.length > 0) ? 'validated' : 'all',
  );

  // Include Map inspector's open feature in the set of open keys so comments/votes load for it too.
  const activeOpenKeys = useMemo(() => {
    if (!route.inspFeature) return openRows;
    const next = new Set(openRows);
    next.add(`entry-${route.inspFeature}`);
    return next;
  }, [openRows, route.inspFeature]);

  const workshop = useWorkshop(data, activeOpenKeys, loadNotes);
  const { plan } = workshop;

  const returnHash = useMemo(() => toHash(route, plan), [route, plan]);

  const updateRoute = useCallback((next: RouteState, push = false) => {
    setRoute(next);
    if (typeof window === 'undefined') return;
    const hash = toHash(next, plan);
    const target = `${window.location.pathname}${window.location.search}${hash}`;
    const current = `${window.location.pathname}${window.location.search}${window.location.hash}`;
    if (target === current) return;
    if (push) window.history.pushState(null, '', target);
    else window.history.replaceState(null, '', target);
  }, [plan]);

  // Keep route synchronized with browser Back/Forward and hash changes.
  useEffect(() => {
    const sync = () => {
      const parsed = parseRoute(window.location.hash, plan);
      setRoute(parsed);
      if (parsed.openKey) {
        setOpenRows((cur) => (cur.has(parsed.openKey!) ? cur : new Set(cur).add(parsed.openKey!)));
      }
    };
    window.addEventListener('hashchange', sync);
    window.addEventListener('popstate', sync);
    return () => {
      window.removeEventListener('hashchange', sync);
      window.removeEventListener('popstate', sync);
    };
  }, [plan]);

  // Keep account slot attributes and remembered width synchronized with site header.
  useEffect(() => {
    if (!accountSlot) return;
    if (workshop.me === undefined) {
      accountSlot.removeAttribute('data-account');
      accountSlot.setAttribute('aria-busy', 'true');
    } else {
      accountSlot.setAttribute('data-account', workshop.me ? 'in' : 'out');
      accountSlot.removeAttribute('aria-busy');
    }
    if (!workshop.me) return;
    const login = accountSlot.querySelector<HTMLElement>('.ws-login');
    const out = accountSlot.querySelector<HTMLElement>('.ws-link');
    if (!login || !out) return;
    const width = Math.min(200, Math.ceil(login.scrollWidth + 12 + out.offsetWidth));
    try {
      localStorage.setItem(ACCOUNT_WIDTH, String(width));
    } catch {
      // Storage is optional.
    }
  }, [accountSlot, workshop.me]);

  const setTab = (tab: Tab) => {
    updateRoute({ ...route, tab, pillar: null }, true);
  };

  const selectPart = (partId: string, focusFeature: string | null = null) => {
    updateRoute({ ...route, tab: 'map', part: partId, inspFeature: focusFeature }, false);
  };

  const selectInspFeature = (featureId: string | null) => {
    updateRoute({ ...route, tab: 'map', inspFeature: featureId }, false);
  };

  const openPillarForPart = (partId: string) => {
    const pil = plan.pillars.find((p) => p.parts.includes(partId));
    setFeatSearch('');
    updateRoute({ ...route, tab: 'features', featLens: 'full', pillar: pil?.id ?? null }, true);
  };

  const openLens = (featLens: FeatureLens) => {
    updateRoute({ ...route, tab: 'features', featLens, pillar: null }, true);
  };

  const openPillar = (pillarId: string | null) => {
    updateRoute({ ...route, tab: 'features', pillar: pillarId }, true);
  };

  const openFeatureInPillar = (pillarId: string, rowKey: string) => {
    setOpenRows((cur) => new Set(cur).add(rowKey));
    updateRoute({ ...route, tab: 'features', pillar: pillarId, openKey: rowKey }, true);
  };

  const openDecFilter = (decFilter: DecisionFilter) => {
    updateRoute({ ...route, tab: 'technical', decFilter }, false);
  };

  const toggleRow = (key: string) => {
    setOpenRows((cur) => {
      const next = new Set(cur);
      if (next.has(key)) next.delete(key);
      else next.add(key);
      return next;
    });
  };

  const openPropose = (kind: ProposalKind) => {
    setProposeKind(kind);
    setProposeOpen(true);
  };

  const handleProposalSubmitted = (kind: ProposalKind, issueNumber: number) => {
    const key = `issue-${issueNumber}`;
    setProposeOpen(false);
    setOpenRows((cur) => new Set(cur).add(key));
    if (kind === 'technical') {
      setTechSearch('');
      updateRoute({ ...route, tab: 'technical', decFilter: 'proposed', openKey: key }, true);
    } else {
      setFeatSearch('');
      updateRoute({ ...route, tab: 'features', featLens: 'proposed', pillar: null, openKey: key }, true);
    }
  };

  const v01Built = plan.v01Features.filter((f) => f.status === 'built').length;
  const repoUrl = repoAddress(workshop.live.state?.repo ?? 'amontlabs/silo');

  const account = (
    <Account
      me={workshop.me}
      signIn={loginUrl(returnHash)}
      onSignOut={() => void workshop.signOut()}
    />
  );

  return (
    <div className="ws">
      {accountSlot ? createPortal(account, accountSlot) : accountSlot === false ? null : (
        <div className="ws-inline-account">{account}</div>
      )}

      {/* Compact 2-row Workshop header */}
      <header className="ws-head">
        <div className="ws-head-row">
          <h1 className="ws-h1">Workshop</h1>
          <div className="ws-controls">
            <div className="ws-seg" role="tablist" aria-label="Workshop views">
              <button
                type="button"
                role="tab"
                aria-selected={route.tab === 'map'}
                aria-pressed={route.tab === 'map'}
                onClick={() => setTab('map')}
              >
                Map
              </button>
              <button
                type="button"
                role="tab"
                aria-selected={route.tab === 'features'}
                aria-pressed={route.tab === 'features'}
                onClick={() => setTab('features')}
              >
                Features
              </button>
              <button
                type="button"
                role="tab"
                aria-selected={route.tab === 'technical'}
                aria-pressed={route.tab === 'technical'}
                onClick={() => setTab('technical')}
              >
                Technical
              </button>
            </div>
            <button
              type="button"
              className="ws-btn-primary"
              aria-expanded={proposeOpen}
              onClick={() => {
                if (proposeOpen) setProposeOpen(false);
                else openPropose(route.tab === 'technical' ? 'technical' : 'suggestion');
              }}
            >
              + Propose
            </button>
          </div>
        </div>

        <div className="ws-pulse">
          <button
            type="button"
            className="ws-pulse-stat"
            onClick={() => { setFeatSearch(''); openLens('v0.1'); }}
          >
            <i className="ws-dot is-amber" />
            <span>{v01Built} / {plan.v01Features.length} toward {FIRST_RELEASE}</span>
          </button>
          <span aria-hidden="true">·</span>
          <button
            type="button"
            className="ws-pulse-stat"
            onClick={() => { setFeatSearch(''); openLens('full'); }}
          >
            <i className="ws-dot is-dim" />
            <span>{plan.builtFeatures.length} / {plan.activeFeatures.length} full product</span>
          </button>
          <span aria-hidden="true">·</span>
          <button
            type="button"
            className="ws-pulse-stat"
            onClick={() => setTab('technical')}
          >
            <i className="ws-dot is-ok" />
            <span>{plan.validatedCount} / {plan.guarantees.length} guarantees validated</span>
          </button>
        </div>
      </header>

      {/* Notices (sign-in failure, write failure, offline retry) */}
      {workshop.signinFailed ? (
        <div className="ws-banner" role="status">
          Sign-in did not complete. Try signing in again, or comment directly on GitHub.
        </div>
      ) : null}
      {workshop.notice ? (
        <div className="ws-banner" role="status">{workshop.notice}</div>
      ) : null}
      {workshop.offline && !workshop.liveOk ? (
        <div className="ws-banner" role="status">
          <span>Showing the built plan without live GitHub counts.</span>
          <button type="button" className="ws-inline-link" onClick={workshop.retry}>Retry</button>
        </div>
      ) : null}

      {/* Proposal drawer */}
      {proposeOpen ? (
        <ProposeSheet
          kind={proposeKind}
          onKind={setProposeKind}
          onClose={() => setProposeOpen(false)}
          onSubmitted={handleProposalSubmitted}
          workshop={workshop}
          returnHash={returnHash}
        />
      ) : null}

      {/* Active view */}
      <div className="ws-body">
        {route.tab === 'map' ? (
          <MapView
            plan={plan}
            selectedPart={route.part}
            inspFeature={route.inspFeature}
            onSelectPart={selectPart}
            onSelectFeature={selectInspFeature}
            onOpenTechnical={() => setTab('technical')}
            onOpenPillarForPart={openPillarForPart}
            onOpenPropose={openPropose}
            workshop={workshop}
            returnHash={returnHash}
          />
        ) : route.tab === 'features' ? (
          <FeaturesView
            plan={plan}
            lens={route.featLens}
            pillarId={route.pillar}
            search={featSearch}
            openRows={openRows}
            onLens={openLens}
            onPillar={openPillar}
            onOpenFeature={openFeatureInPillar}
            onSearch={setFeatSearch}
            onToggleRow={toggleRow}
            onOpenPartOnMap={(partId) => selectPart(partId)}
            onOpenPropose={openPropose}
            workshop={workshop}
            returnHash={returnHash}
          />
        ) : (
          <TechnicalView
            plan={plan}
            guarFilter={guarFilter}
            decFilter={route.decFilter}
            search={techSearch}
            openRows={openRows}
            onGuarFilter={setGuarFilter}
            onDecFilter={openDecFilter}
            onSearch={setTechSearch}
            onToggleRow={toggleRow}
            onOpenPartOnMap={(partId) => selectPart(partId)}
            onOpenPropose={openPropose}
            workshop={workshop}
            returnHash={returnHash}
          />
        )}
      </div>

      {/* Bottom strip linking to home page videos & GitHub plan */}
      <div className="ws-bottom">
        <div className="ws-video-links">
          <span>Watch:</span>
          <a href="/?watch=overview">Product overview (2:41) ↗</a>
          <span>·</span>
          <a href="/?watch=architecture">Technical overview (4:21) ↗</a>
        </div>
        <a href={`${repoUrl}/tree/main/plan`} target="_blank" rel="noopener noreferrer">
          Full plan &amp; vocabulary on GitHub ↗
        </a>
      </div>

      <span className="sr-only" aria-live="polite">{workshop.announce}</span>
    </div>
  );
}
