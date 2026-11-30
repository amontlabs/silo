import { describe, expect, it } from 'vitest';
import { buildPlan } from './plan';
import type { BuildData } from './plan';
import { defaultRoute, parseRoute, toHash } from './routes';

const DATA: BuildData = {
  parts: [
    { id: 'engine', title: 'The engine', line: 'Core.' },
    { id: 'boundary', title: 'The boundary', line: 'Edge.' },
  ],
  stages: [{ id: 'mvp', title: 'v0.1', line: 'First.' }],
  entries: [
    {
      id: 'engine-program-and-clients', kind: 'feature', part: 'engine', stage: 'mvp', position: 1,
      name: 'Engine program', what: 'Runs.', needs: [], verdict: 'take', by: null,
      replaces: [], replacedBy: null, started: null, built: '2026-10-01', notes: false,
    },
    {
      id: 'engine-language', kind: 'decision', part: 'engine', stage: 'mvp', position: 2,
      name: 'Language?', what: 'Zig.', needs: [], verdict: 'take', by: null,
      replaces: [], replacedBy: null, started: null, built: null, notes: false,
    },
  ],
  properties: [],
  principles: [],
  hasMap: false,
};

const plan = buildPlan(DATA, null);

describe('routes.ts', () => {
  it('parses and serializes Map, Features, and Technical routes', () => {
    expect(parseRoute('', plan)).toEqual(defaultRoute(plan));
    expect(toHash(defaultRoute(plan), plan)).toBe('');

    const mapPart = parseRoute('#map/boundary', plan);
    expect(mapPart).toMatchObject({ tab: 'map', part: 'boundary', inspFeature: null });
    expect(toHash(mapPart, plan)).toBe('#map/boundary');

    const v01 = parseRoute('#features/v0.1', plan);
    expect(v01).toMatchObject({ tab: 'features', featLens: 'v0.1', pillar: null });
    expect(toHash(v01, plan)).toBe('#features/v0.1');

    const pillar = parseRoute('#features/core', plan);
    expect(pillar).toMatchObject({ tab: 'features', pillar: 'core' });
    expect(toHash(pillar, plan)).toBe('#features/core');

    const techProp = parseRoute('#technical/proposed', plan);
    expect(techProp).toMatchObject({ tab: 'technical', decFilter: 'proposed' });
    expect(toHash(techProp, plan)).toBe('#technical/proposed');
  });

  it('keeps legacy deep links working across features, decisions, product, and suggestions', () => {
    expect(parseRoute('#suggested/42', plan)).toMatchObject({ tab: 'features', featLens: 'proposed', openKey: 'issue-42' });
    expect(parseRoute('#product/engine-language', plan)).toMatchObject({ tab: 'technical', openKey: 'entry-engine-language' });
    expect(parseRoute('#engine/engine-program-and-clients', plan)).toMatchObject({ tab: 'map', part: 'engine', inspFeature: 'engine-program-and-clients' });
    expect(parseRoute('#engine/engine-language', plan)).toMatchObject({ tab: 'technical', decFilter: 'decided', openKey: 'entry-engine-language' });
    expect(parseRoute('#technical/engine-language', plan)).toMatchObject({ tab: 'technical', decFilter: 'decided', openKey: 'entry-engine-language' });
  });
});
