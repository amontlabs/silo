// The plan as the repository holds it, in plan/: read with tools/plan/read and checked with tools/plan/check
// at build time. Any error stops the build with the file, the field and the fix.
import { existsSync } from 'node:fs';
import { join } from 'node:path';
import { checkFiles, formatProblem } from '../../../tools/plan/check/index.js';
import { loadDir, parsePlan } from '../../../tools/plan/read/index.js';
import { hasSiloMap } from './map.ts';
import type { BuildData, Entry, Guarantee, Notes, Principle, Verdict } from './plan.ts';

export const PLAN_DIR = 'plan';

export class PlanFileError extends Error {}

interface RawEntry {
  id: string;
  kind: 'decision' | 'feature';
  part: string | null;
  stage: string;
  position: number;
  notes?: string;
  name?: string;
  what?: string;
  asks?: string;
  answer?: string;
  needs?: string[];
  verdict?: string;
  by?: string;
  replaces?: string[];
  replaced_by?: string;
  started?: string;
  built?: string;
}

interface RawProperty {
  id: string;
  part: string | null;
  says: string;
  kind?: string;
  check?: string | string[];
  at?: string | string[];
  from?: string;
}

interface RawPrinciple {
  id: string;
  says: string;
  asks: string;
  known_as?: string;
  why?: string;
}

interface RawPlan {
  parts: { id: string; title: string; line: string }[];
  stages: { id: string; title: string; line: string; entries: string[] }[];
  entries: Record<string, RawEntry>;
  properties: RawProperty[];
  principles: RawPrinciple[];
}

const hasNotes = (raw: RawEntry) => typeof raw.notes === 'string' && raw.notes.trim() !== '';
const ordered = (plan: RawPlan): RawEntry[] => plan.stages.flatMap((stage) => stage.entries).map((id) => plan.entries[id]).filter(Boolean);
const stringList = (value: unknown): string[] => {
  if (typeof value === 'string') return value ? [value] : [];
  if (Array.isArray(value)) return value.filter((item): item is string => typeof item === 'string' && item.length > 0);
  return [];
};

export function toNotes(plan: RawPlan): Notes {
  const notes: Notes = {};
  for (const raw of ordered(plan)) if (hasNotes(raw)) notes[raw.id] = raw.notes as string;
  return notes;
}

export function toBuildData(plan: RawPlan): BuildData {
  const entries: Entry[] = ordered(plan).map((raw) => ({
    id: raw.id,
    kind: raw.kind,
    part: raw.part,
    stage: raw.stage,
    position: raw.position,
    name: (raw.kind === 'decision' ? raw.asks : raw.name) ?? '',
    what: (raw.kind === 'decision' ? raw.answer : raw.what) ?? null,
    needs: Array.isArray(raw.needs) ? raw.needs : [],
    verdict: (raw.verdict ?? null) as Verdict | null,
    by: raw.verdict && raw.by === 'agents' ? 'agents' : null,
    replaces: Array.isArray(raw.replaces) ? raw.replaces : [],
    replacedBy: typeof raw.replaced_by === 'string' ? raw.replaced_by : null,
    started: raw.started ?? null,
    built: raw.built ?? null,
    notes: hasNotes(raw),
  }));

  const properties: Guarantee[] = (plan.properties ?? []).map((prop) => ({
    id: prop.id,
    part: prop.part ?? null,
    says: prop.says,
    kind: (prop.kind === 'liveness' || prop.kind === 'measured' ? prop.kind : 'safety'),
    check: stringList(prop.check),
    at: stringList(prop.at),
    from: typeof prop.from === 'string' ? prop.from : null,
  }));

  const principles: Principle[] = (plan.principles ?? []).map((pr) => ({
    id: pr.id,
    says: pr.says,
    asks: pr.asks,
    knownAs: typeof pr.known_as === 'string' ? pr.known_as : null,
    why: typeof pr.why === 'string' ? pr.why : null,
  }));

  const parts = plan.parts.map((part) => ({ id: part.id, title: part.title, line: part.line }));

  return {
    parts,
    stages: plan.stages.map((stage) => ({ id: stage.id, title: stage.title, line: stage.line })),
    entries,
    properties,
    principles,
    hasMap: hasSiloMap(parts.map((p) => p.id)),
  };
}

export function checkedPlan(files: Map<string, string>, exists?: (path: string) => boolean): RawPlan {
  const { errors } = checkFiles(files, exists ? { exists } : {});
  if (errors.length) throw new PlanFileError(errors.map(formatProblem).join('\n'));
  return parsePlan(files).plan as RawPlan;
}

export function buildDataFrom(files: Map<string, string>, exists?: (path: string) => boolean): BuildData {
  return toBuildData(checkedPlan(files, exists));
}

export function notesFrom(files: Map<string, string>): Notes {
  return toNotes(checkedPlan(files));
}

export function planDir(repository: string, env: Record<string, string | undefined> = process.env): string {
  return env.WORKSHOP_PLAN || join(repository, PLAN_DIR);
}

function planFilesIn(dir: string): Map<string, string> {
  try {
    return loadDir(dir);
  } catch {
    throw new PlanFileError(`${dir}: cannot be read`);
  }
}

export function readBuildData(repository: string): BuildData {
  return buildDataFrom(planFilesIn(planDir(repository)), (path) => existsSync(join(repository, path)));
}

export function readNotes(repository: string): Notes {
  return notesFrom(planFilesIn(planDir(repository)));
}
