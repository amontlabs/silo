import { join, resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import { buildDataFrom, PlanFileError, readBuildData, readNotes } from './data';
import { SILO_MAP_PARTS } from './map';
import { buildPlan } from './plan';

const REPOSITORY = resolve(process.cwd(), '..');
const SAMPLE = join(REPOSITORY, 'tools', 'plan', 'test', 'fixtures', 'sample');

describe('data.ts', () => {
  it('reads the real plan/ directory with all 13 architecture parts, guarantees, and principles', () => {
    const data = readBuildData(REPOSITORY);
    expect(data.hasMap).toBe(true);
    expect(data.parts.map((p) => p.id)).toEqual(expect.arrayContaining([...SILO_MAP_PARTS]));
    expect(data.entries.some((e) => e.kind === 'feature' && e.built !== null)).toBe(true);
    expect(data.properties.length).toBeGreaterThan(0);
    expect(data.properties.some((p) => p.at.length > 0)).toBe(true);
    expect(data.principles.length).toBeGreaterThan(0);

    const plan = buildPlan(data, null);
    expect(plan.pillars).toHaveLength(6);
    expect(plan.v01Features.length).toBeGreaterThan(0);
    expect(plan.validatedCount).toBeGreaterThan(0);
  });

  it('reads the sample fixture plan with hasMap=false and falls back to part-based pillars', () => {
    const prev = process.env.WORKSHOP_PLAN;
    process.env.WORKSHOP_PLAN = SAMPLE;
    try {
      const data = readBuildData(REPOSITORY);
      expect(data.hasMap).toBe(false);
      expect(data.parts.length).toBeGreaterThan(0);
      const plan = buildPlan(data, null);
      expect(plan.hasMap).toBe(false);
      expect(plan.pillars.length).toBeGreaterThan(0);
      const notes = readNotes(REPOSITORY);
      expect(typeof notes).toBe('object');
    } finally {
      if (prev === undefined) delete process.env.WORKSHOP_PLAN;
      else process.env.WORKSHOP_PLAN = prev;
    }
  });

  it('throws PlanFileError on invalid plan files', () => {
    const files = new Map<string, string>([
      ['parts.json', '{ bad json'],
      ['order.json', '[]'],
      ['words.json', '[]'],
      ['principles.json', '[]'],
      ['properties.json', '[]'],
    ]);
    expect(() => buildDataFrom(files)).toThrow(PlanFileError);
  });
});
