// Clean shareable URL hashes for the three Workshop views, plus backward compatibility with old hashes.
import { PILLAR_DEFS } from './plan';
import type { Plan } from './plan';

export type Tab = 'map' | 'features' | 'technical';
export type FeatureLens = 'full' | 'built' | 'v0.1' | 'proposed';
export type DecisionFilter = 'open' | 'decided' | 'proposed';

export interface RouteState {
  tab: Tab;
  /** Selected part in Map view. */
  part: string;
  /** Feature focused inside Map's inline inspector. */
  inspFeature: string | null;
  /** Active lens in Features view. */
  featLens: FeatureLens;
  /** Expanded pillar id in Features view, or null for the 6-pillar overview. */
  pillar: string | null;
  /** Active filter in Technical decisions list. */
  decFilter: DecisionFilter;
  /** Row key expanded from a deep link (`entry-<id>` or `issue-<n>`). */
  openKey: string | null;
}

const PILLAR_IDS = new Set(PILLAR_DEFS.map((p) => p.id));

export function defaultPart(plan: Plan): string {
  if (plan.partById.has('engine')) return 'engine';
  return plan.parts.find((p) => p.built > 0 || p.v01 > 0)?.part.id ?? plan.parts[0]?.part.id ?? '';
}

export function defaultRoute(plan: Plan): RouteState {
  return {
    tab: 'map',
    part: defaultPart(plan),
    inspFeature: null,
    featLens: 'full',
    pillar: null,
    decFilter: 'open',
    openKey: null,
  };
}

export function parseRoute(hash: string, plan: Plan): RouteState {
  const base = defaultRoute(plan);
  const raw = hash.replace(/^#/, '').trim();
  if (!raw) return base;
  const segments = raw.split('/').map((s) => {
    try { return decodeURIComponent(s); } catch { return s; }
  }).filter(Boolean);
  const [first, second] = segments;
  if (!first) return base;

  // Legacy addresses kept working cleanly
  if (first === 'suggested') return { ...base, tab: 'features', featLens: 'proposed', openKey: second ? `issue-${second}` : null };
  if (first === 'product') return { ...base, tab: 'technical', openKey: second ? `entry-${second}` : null };

  if (first === 'map') {
    const part = second && plan.partById.has(second) ? second : base.part;
    return { ...base, tab: 'map', part };
  }

  if (first === 'features') {
    if (!second) return { ...base, tab: 'features' };
    if (second === 'built' || second === 'v0.1' || second === 'proposed') return { ...base, tab: 'features', featLens: second };
    if (PILLAR_IDS.has(second) || plan.pillars.some((p) => p.id === second)) return { ...base, tab: 'features', pillar: second };
    const feat = plan.features.find((f) => f.id === second);
    if (feat) {
      const pil = plan.pillars.find((p) => feat.part !== null && p.parts.includes(feat.part));
      return { ...base, tab: 'features', pillar: pil?.id ?? null, openKey: feat.key };
    }
    return { ...base, tab: 'features' };
  }

  if (first === 'technical') {
    if (!second) return { ...base, tab: 'technical' };
    if (second === 'open' || second === 'decided' || second === 'proposed') return { ...base, tab: 'technical', decFilter: second };
    const dec = plan.decisions.find((d) => d.id === second);
    if (dec) return { ...base, tab: 'technical', decFilter: dec.status === 'decided' ? 'decided' : 'open', openKey: dec.key };
    return { ...base, tab: 'technical' };
  }

  // Direct part or legacy #<part>/<entryId>
  if (plan.partById.has(first)) {
    if (!second) return { ...base, tab: 'map', part: first };
    const dec = plan.decisions.find((d) => d.id === second);
    if (dec) return { ...base, tab: 'technical', decFilter: dec.status === 'decided' ? 'decided' : 'open', openKey: dec.key };
    const feat = plan.features.find((f) => f.id === second);
    if (feat) return { ...base, tab: 'map', part: first, inspFeature: feat.id };
    return { ...base, tab: 'map', part: first };
  }

  return base;
}

export function toHash(route: RouteState, plan: Plan): string {
  if (route.tab === 'map') {
    if (route.inspFeature) return `#${route.part}/${route.inspFeature}`;
    if (route.part && route.part !== defaultPart(plan)) return `#map/${route.part}`;
    return '';
  }
  if (route.tab === 'features') {
    if (route.pillar) return `#features/${route.pillar}`;
    if (route.featLens !== 'full') return `#features/${route.featLens}`;
    return '#features';
  }
  if (route.decFilter === 'proposed') return '#technical/proposed';
  return '#technical';
}
