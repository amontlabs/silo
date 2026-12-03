// The Workshop's model: the plan built into the page, merged with live GitHub state.
// Every feature, decision, guarantee, and count comes straight from plan/ via tools/plan/model.
import { entryStatus as modelStatus } from '../../../tools/plan/model/index.js';
import type { Verdict } from '../../../tools/plan/model/status.js';

export type { Verdict };

export type Status = 'built' | 'building' | 'decided' | 'undecided' | 'dropped' | 'replaced';

export interface Entry {
  id: string;
  kind: 'decision' | 'feature';
  /** The part it belongs to; null for a decision of the whole product. */
  part: string | null;
  stage: string;
  /** Place in order.json, from 1. */
  position: number;
  /** A feature's `name`, a decision's `asks`. */
  name: string;
  /** A feature's `what`, a decision's `answer` (null while it has none). */
  what: string | null;
  needs: string[];
  verdict: Verdict | null;
  by: 'agents' | null;
  replaces: string[];
  replacedBy: string | null;
  started: string | null;
  built: string | null;
  notes: boolean;
}

export interface Guarantee {
  id: string;
  part: string | null;
  says: string;
  kind: 'safety' | 'liveness' | 'measured';
  check: string[];
  at: string[];
  from: string | null;
}

export interface Principle {
  id: string;
  says: string;
  asks: string;
  knownAs: string | null;
  why: string | null;
}

export interface Stage {
  id: string;
  title: string;
  line: string;
}

export interface Part {
  id: string;
  title: string;
  line: string;
}

export type Notes = Record<string, string>;

export interface BuildData {
  parts: Part[];
  stages: Stage[];
  entries: Entry[];
  properties: Guarantee[];
  principles: Principle[];
  /** True when the plan holds all 13 parts of the Silo architecture map. */
  hasMap: boolean;
}

export type ProposalKind = 'suggestion' | 'technical';

export interface LiveIssue {
  kind: 'entry' | ProposalKind;
  entry: string | null;
  title: string;
  state: 'open' | 'closed';
  reason: null | 'completed' | 'not_planned';
  up: number;
  comments: number;
  author: string;
  bot: boolean;
  createdAt: string;
  closedAt: string | null;
}

export interface LiveState {
  repo: string;
  fetchedAt: string;
  issues: Record<string, LiveIssue>;
  threads?: Record<string, number>;
  old?: boolean;
}

export type RowKind = 'entry' | ProposalKind;

export interface Row {
  key: string;
  id: string;
  kind: RowKind;
  of: Entry['kind'] | null;
  name: string;
  what: string | null;
  /** Curated short headline for technical decisions, or null. */
  headline: string | null;
  /** Curated short one-line summary for technical decisions, or null. */
  summary: string | null;
  issue: number | null;
  status: Status;
  stage: string | null;
  /** Release label shown to visitors (e.g. 'v0.1') when targeted for the first release. */
  release: string | null;
  part: string | null;
  n: number | null;
  notes: boolean;
  verdict: Verdict | null;
  by: 'agents' | null;
  started: string | null;
  built: string | null;
  author: string | null;
  up: number | null;
  comments: number | null;
  replaces: string[];
  replacedBy: string | null;
  date: string | null;
  closedAt: string | null;
  closed: boolean;
}

export interface PillarDef {
  id: string;
  title: string;
  desc: string;
  parts: string[];
  highlights: string[];
}

export interface PillarGroup extends PillarDef {
  features: Row[];
  built: number;
  building: number;
  v01: number;
  total: number;
}

export interface PartSummary {
  part: Part;
  features: Row[];
  decisions: Row[];
  built: number;
  building: number;
  v01: number;
  total: number;
  guarantees: number;
  validatedGuarantees: number;
}

export interface ArchCard {
  eyebrow: string;
  title: string;
  body: string;
}

export interface Plan {
  parts: PartSummary[];
  partById: ReadonlyMap<string, PartSummary>;
  features: Row[];
  decisions: Row[];
  /** Active features (not dropped). */
  activeFeatures: Row[];
  /** Features already built. */
  builtFeatures: Row[];
  /** Features targeted for v0.1 (stage === 'mvp', not dropped). */
  v01Features: Row[];
  /** Six visual capability pillars for the full product vision. */
  pillars: PillarGroup[];
  /** Community feature proposals (workshop:suggestion). */
  featureProposals: Row[];
  /** Community technical proposals (workshop:technical). */
  technicalProposals: Row[];
  /** Guarantees (plan properties), validated first. */
  guarantees: Guarantee[];
  validatedCount: number;
  principles: Principle[];
  hasMap: boolean;
}

export const FIRST_RELEASE = 'v0.1';

export const ARCH_CARDS: readonly ArchCard[] = [
  {
    eyebrow: 'Engine',
    title: 'Zig core + per-VM helpers',
    body: 'Pure deterministic state machine with injected I/O. One helper per VM holds the boundary and outlives restarts.',
  },
  {
    eyebrow: 'Isolation',
    title: 'Hostile VMs, outside boundary',
    body: 'Zero approval prompts inside the VM. Network limits, TLS inspection, and wire-only secret swaps happen strictly outside.',
  },
  {
    eyebrow: 'Policy model',
    title: 'Facts → Rules · Guesses → Precautions',
    body: 'Only exact outside facts (or you) can grant or destroy. Reports and classifier opinions trigger protective actions only.',
  },
  {
    eyebrow: 'Verification',
    title: 'TLA+ + deterministic fault simulation',
    body: 'Throwaway TLC models before concurrent code; Zig core/disk simulator, OOM injection, fuzzing, and hostile tests.',
  },
];

export const PILLAR_DEFS: readonly PillarDef[] = [
  {
    id: 'compute',
    title: 'Isolated computers & agents',
    desc: 'Unmodified agents running at full speed in macOS & Linux VMs, with real desktops and plain-text recipes.',
    parts: ['computers', 'agent-programs', 'recipes'],
    highlights: ['computers-linux-main-on-a-mac', 'agent-programs-reach-every-computer', 'computers-main-on-a-mac', 'made-from-a-recipe'],
  },
  {
    id: 'edge',
    title: 'Boundary, network & secrets',
    desc: 'Network limits, wire-only secret swaps, held asks, and full LLM call visibility enforced strictly outside.',
    parts: ['boundary', 'traffic'],
    highlights: ['secrets-held-outside', 'open-limited-or-closed', 'model-traffic-read', 'held-requests-and-asks'],
  },
  {
    id: 'memory',
    title: 'Outside record & rewind',
    desc: 'Outside record of model calls and disk diffs, plus automatic CoW checkpoints and instant forks.',
    parts: ['record', 'going-back'],
    highlights: ['record-of-a-computer', 'checkpoints-taken-on-their-own', 'forking-a-computer', 'a-path-from-a-checkpoint'],
  },
  {
    id: 'policy',
    title: 'Rules, classifiers & extensions',
    desc: 'Deterministic hard rules on facts, protective precautions on guesses, and isolated VM extensions.',
    parts: ['rules', 'opinions', 'extensions'],
    highlights: ['allow-hold-or-deny', 'spend-per-conversation', 'said-compared-with-done', 'transaction-guard'],
  },
  {
    id: 'surfaces',
    title: 'App, CLI & receipts',
    desc: 'Native Swift Mac app, scriptable silo CLI, and shareable verified receipts for every run and PR.',
    parts: ['views'],
    highlights: ['mac-app', 'silo-command', 'receipts-of-work', 'receipts-on-pull-requests'],
  },
  {
    id: 'core',
    title: 'Engine & verification',
    desc: 'Deterministic Zig engine, crash-resilient per-VM helpers, fault simulators, and hostile verification.',
    parts: ['engine', 'checking'],
    highlights: ['engine-program-and-clients', 'engine-outlived-by-computers', 'simulated-core-histories', 'hostile-tests-on-the-real-thing'],
  },
];

/** Curated statement headlines + scannable summaries for key architectural decisions. */
export const DECISION_META: Readonly<Record<string, { head: string; sum: string; featured?: 'open' | 'decided' }>> = {
  'linux-vm-engine': { head: 'Linux VM engine', sum: 'libkrun with Silo patches on Mac & Linux', featured: 'open' },
  'ending-the-encrypted-connection': { head: 'Model traffic inspection', sum: 'Selective TLS termination at the boundary', featured: 'open' },
  'secret-and-prompt-cache': { head: 'Secret wire swap & prompt cache', sum: 'Byte-preserving substitution keeps provider caches warm', featured: 'open' },
  'network-stack': { head: 'Boundary network stack', sum: 'One Silo-owned stack across Linux and macOS VMs', featured: 'open' },
  'which-process-holds-the-boundary': { head: 'Per-VM helper boundary', sum: 'Helper holds VM + boundary so rules survive engine restarts', featured: 'open' },
  'fork-shares-disk-blocks': { head: 'Copy-on-write fork storage', sum: 'Forks share parent disk blocks via APFS CoW', featured: 'open' },
  'processes-from-inside-linux': { head: 'In-kernel Linux observer', sum: 'Small observer built into Silo’s Linux kernel for process reports', featured: 'open' },
  'matching-reports-to-facts': { head: 'Exact-key report matching', sum: 'Match inside reports to outside facts by exact keys, never timestamps', featured: 'open' },
  'guarantees-outside-the-computer': { head: 'Outside guarantee boundary', sum: 'Every safety and liveness property enforced outside the VM', featured: 'open' },
  'computer-reached-over-ssh': { head: 'Named SSH computer access', sum: 'Reach every VM over SSH from any terminal, editor, or agent app', featured: 'open' },
  'network-modes': { head: 'Open, limited, or closed network', sum: 'Three modes per computer; Mac, LAN, VPN, and metadata always blocked', featured: 'open' },
  'secret-placeholder': { head: 'Placeholder wire swap', sum: 'VM sees only placeholders; boundary swaps real values mid-flight', featured: 'open' },
  'checkpoint-per-system': { head: 'Outside copy-on-write checkpoints', sum: 'Snapshots taken from outside the VM without trusting the guest', featured: 'open' },
  'mac-app-design': { head: 'Mac app design', sum: 'Native Swift views-only client following engine events', featured: 'open' },
  'what-a-receipt-is': { head: 'Verified work receipts', sum: 'Outside account of model calls, file diffs, and hosts for a run or fork', featured: 'open' },
  'record-path-and-core': { head: 'Dedicated record path', sum: 'Facts flow to storage on their own path without stalling the core', featured: 'open' },

  'engine-language': { head: 'Zig engine core', sum: 'Deterministic memory, compile-time exhaustiveness, C ABI', featured: 'decided' },
  'engine-shape': { head: 'Pure core + effect drivers', sum: 'Core decides transitions and touches zero I/O', featured: 'decided' },
  'protocol-model-before-code': { head: 'Throwaway TLA+ before code', sum: 'TLC check on concurrent protocols; permanent checks in Zig' },
  'protocol-model-before-code-v2': { head: 'Upfront TLA+ archived in research', sum: 'TLC check before code, specs kept under research/; permanent checks in Zig', featured: 'decided' },
  'file-changes-from-outside': { head: 'Outside file diffs', sum: 'Compare virtual disks between checkpoints from outside', featured: 'decided' },
  'record-queried-with-ordinary-tools': { head: 'JSON-lines record export', sum: 'Read-only JSONL stream via silo for grep, jq, and SIEMs', featured: 'decided' },
  'security-framing': { head: 'Hostile-agent threat model', sum: 'Assume prompt injection inside; zero prompts, hard outside limits', featured: 'decided' },
  'law-of-triggers': { head: 'Less sure, less power', sum: 'Opinions and inside reports trigger protective precautions only', featured: 'decided' },
  'extension-manifest': { head: 'Isolated extension VMs', sum: 'Every extension runs in its own VM from a manifest', featured: 'decided' },
  'core-simulator': { head: 'Deterministic core simulator', sum: 'Single-process simulation under injected crashes, drops, and OOM', featured: 'decided' },
  'device-not-shared': { head: 'Zero host sharing', sum: 'Nothing from your Mac is mounted or shared into a computer', featured: 'decided' },
  'main-and-its-agents': { head: 'One main computer + forks', sum: 'Long-lived main VM for daily work; copy-on-write forks for tasks', featured: 'decided' },
  'engine-design': { head: 'Single deterministic engine', sum: 'App, CLI, and helpers share one authenticated event protocol', featured: 'decided' },
};

/** Short, crisp headline for any decision, even uncurated ones found via search. */
export function decisionHeadline(id: string, asks: string): string {
  const curated = DECISION_META[id];
  if (curated) return curated.head;
  const words = id.replace(/-/g, ' ');
  if (words.length <= 44) return words.charAt(0).toUpperCase() + words.slice(1);
  return asks;
}

/** First concise clause of a decision's answer for one-line scanning. */
export function decisionSummary(id: string, answer: string | null): string {
  const curated = DECISION_META[id];
  if (curated) return curated.sum;
  if (!answer) return 'Open question awaiting input';
  const clean = answer.replace(/\s+/g, ' ').trim();
  const sentence = clean.match(/^[^.!?]+[.!?]/)?.[0] ?? clean;
  return sentence.length > 96 ? `${sentence.slice(0, 93).replace(/\s+\S*$/, '')}…` : sentence.replace(/\.$/, '');
}

type ModelEntry = Parameters<typeof modelStatus>[0];

function modelEntry(entry: Entry): ModelEntry {
  return {
    kind: entry.kind,
    ...(entry.verdict ? { verdict: entry.verdict } : {}),
    ...(entry.kind === 'decision' && entry.what !== null ? { answer: entry.what } : {}),
    ...(entry.started ? { started: entry.started } : {}),
    ...(entry.built ? { built: entry.built } : {}),
    ...(entry.kind === 'decision' && entry.replacedBy !== null ? { replaced_by: entry.replacedBy } : {}),
    needs: entry.needs,
  };
}

export function entryStatuses(entries: Entry[]): Map<string, Status> {
  const models: Record<string, ModelEntry> = Object.fromEntries(entries.map((entry) => [entry.id, modelEntry(entry)]));
  return new Map(entries.map((entry) => {
    switch (modelStatus(models[entry.id], models)) {
      case 'built': return [entry.id, 'built'];
      case 'building': return [entry.id, 'building'];
      case 'dropped': return [entry.id, 'dropped'];
      case 'replaced': return [entry.id, 'replaced'];
      case 'taken': case 'ready': return [entry.id, 'decided'];
      default: return [entry.id, 'undecided'];
    }
  }));
}

// Only the plan says what is built: a proposal the plan takes is shown as its entry. A proposal's issue closed as
// "completed" says nothing, since its author, a visitor, can close it with either reason.
function proposalStatus(live: LiveIssue): Status {
  if (live.state === 'closed' && live.reason === 'not_planned') return 'dropped';
  return 'undecided';
}

export function featurePip(row: Row): 'built' | 'building' | 'next' | 'plan' {
  if (row.status === 'built') return 'built';
  if (row.status === 'building') return 'building';
  if (row.release !== null) return 'next';
  return 'plan';
}

export function featureBadge(row: Row): string {
  if (row.status === 'built') return 'Built';
  if (row.status === 'building') return 'Building';
  if (row.release) return row.release;
  return 'Planned';
}

/** Formats property check methods for compact pills. */
export function formatCheckMethod(checks: readonly string[]): string {
  if (!checks.length) return 'check';
  return checks.map((c) => {
    if (c === 'bounded exhaustive test') return 'exhaustive';
    return c;
  }).join(' + ');
}

export function buildPlan(data: BuildData, live: LiveState | null, closedKeys: ReadonlySet<string> = new Set()): Plan {
  const issues = live?.issues ?? {};
  const threads = live?.threads ?? {};
  const threadNumbers = new Set(Object.values(threads));
  const statuses = entryStatuses(data.entries);

  const attachLive = (row: Row) => {
    const issue = row.issue === null ? undefined : issues[row.issue];
    if (issue) {
      row.up = issue.up;
      row.comments = issue.comments;
      row.closedAt = issue.closedAt;
      row.closed = row.kind === 'entry' && (issue.state === 'closed' || closedKeys.has(row.key));
    } else if (live && row.kind === 'entry') {
      row.up = 0;
      row.comments = 0;
    }
  };

  const entryRows: Row[] = [];
  for (const entry of data.entries) {
    const status = statuses.get(entry.id) as Status;
    const isDecision = entry.kind === 'decision';
    const row: Row = {
      key: `entry-${entry.id}`,
      id: entry.id,
      kind: 'entry',
      of: entry.kind,
      name: entry.name,
      what: entry.what,
      headline: isDecision ? decisionHeadline(entry.id, entry.name) : null,
      summary: isDecision ? decisionSummary(entry.id, entry.what) : null,
      issue: Number.isSafeInteger(threads[entry.id]) ? threads[entry.id] : null,
      status,
      stage: entry.stage,
      release: entry.kind === 'feature' && entry.stage === 'mvp' && status !== 'dropped' ? FIRST_RELEASE : null,
      part: entry.part,
      n: entry.position,
      notes: entry.notes,
      verdict: entry.verdict,
      by: entry.by,
      started: entry.started,
      built: entry.built,
      author: null,
      up: null,
      comments: null,
      replaces: isDecision && status !== 'dropped' ? entry.replaces : [],
      replacedBy: entry.replacedBy,
      date: null,
      closedAt: null,
      closed: false,
    };
    attachLive(row);
    entryRows.push(row);
  }

  const features = entryRows.filter((row) => row.of === 'feature');
  const decisions = entryRows.filter((row) => row.of === 'decision');
  const activeFeatures = features.filter((row) => row.status !== 'dropped');
  const builtFeatures = activeFeatures.filter((row) => row.status === 'built');
  const v01Features = activeFeatures.filter((row) => row.release === FIRST_RELEASE);

  const guarantees = [...data.properties].sort((a, b) => Number(b.at.length > 0) - Number(a.at.length > 0));
  const validatedCount = guarantees.filter((g) => g.at.length > 0).length;

  const parts: PartSummary[] = data.parts.map((part) => {
    const partFeats = activeFeatures.filter((f) => f.part === part.id);
    const partDecs = decisions.filter((d) => d.part === part.id && d.status !== 'dropped' && d.status !== 'replaced');
    const partProps = guarantees.filter((g) => g.part === part.id);
    return {
      part,
      features: partFeats,
      decisions: partDecs,
      built: partFeats.filter((f) => f.status === 'built').length,
      building: partFeats.filter((f) => f.status === 'building').length,
      v01: partFeats.filter((f) => f.release === FIRST_RELEASE).length,
      total: partFeats.length,
      guarantees: partProps.length,
      validatedGuarantees: partProps.filter((g) => g.at.length > 0).length,
    };
  });
  const partById = new Map(parts.map((p) => [p.part.id, p]));

  // Build 6 visual pillars for Silo's plan, or fall back to one pillar per part for fixture plans.
  const matchedPillarParts = new Set<string>();
  const curatedPillars: PillarGroup[] = PILLAR_DEFS
    .map((def) => {
      const presentParts = def.parts.filter((pid) => partById.has(pid));
      for (const pid of presentParts) matchedPillarParts.add(pid);
      const list = activeFeatures.filter((f) => f.part !== null && presentParts.includes(f.part));
      return {
        ...def,
        parts: presentParts,
        features: list,
        built: list.filter((f) => f.status === 'built').length,
        building: list.filter((f) => f.status === 'building').length,
        v01: list.filter((f) => f.release === FIRST_RELEASE).length,
        total: list.length,
      };
    })
    .filter((p) => p.parts.length > 0 && p.total > 0);

  const fallbackPillars: PillarGroup[] = parts
    .filter((p) => !matchedPillarParts.has(p.part.id) && p.total > 0)
    .map((p) => ({
      id: p.part.id,
      title: p.part.title,
      desc: p.part.line,
      parts: [p.part.id],
      highlights: p.features.slice(0, 4).map((f) => f.id),
      features: p.features,
      built: p.built,
      building: p.building,
      v01: p.v01,
      total: p.total,
    }));

  const pillars = [...curatedPillars, ...fallbackPillars];

  const makeProposals = (kind: ProposalKind): Row[] => {
    const out: Row[] = [];
    for (const [key, issue] of Object.entries(issues)) {
      if (issue.kind !== kind) continue;
      const number = Number(key);
      if (threadNumbers.has(number)) continue;
      const row: Row = {
        key: `issue-${number}`,
        id: `issue-${number}`,
        kind,
        of: null,
        name: issue.title,
        what: null,
        headline: null,
        summary: null,
        issue: number,
        status: proposalStatus(issue),
        stage: null,
        release: null,
        part: null,
        n: null,
        notes: false,
        verdict: null,
        by: null,
        started: null,
        built: null,
        author: issue.author,
        up: issue.up,
        comments: issue.comments,
        replaces: [],
        replacedBy: null,
        date: issue.createdAt,
        closedAt: issue.closedAt,
        closed: issue.state === 'closed',
      };
      out.push(row);
    }
    const dropped = (row: Row) => (row.status === 'dropped' ? 1 : 0);
    out.sort((a, b) => dropped(a) - dropped(b) || (b.up ?? 0) - (a.up ?? 0) || (a.issue ?? 0) - (b.issue ?? 0));
    return out;
  };

  return {
    parts,
    partById,
    features,
    decisions,
    activeFeatures,
    builtFeatures,
    v01Features,
    pillars,
    featureProposals: makeProposals('suggestion'),
    technicalProposals: makeProposals('technical'),
    guarantees,
    validatedCount,
    principles: data.principles,
    hasMap: data.hasMap,
  };
}

export function allRows(plan: Plan): Row[] {
  return [...plan.features, ...plan.decisions, ...plan.featureProposals, ...plan.technicalProposals];
}

/** Curated + open MVP decisions for the default "Open for input" list in Technical. */
export function openDecisionsOf(plan: Plan): Row[] {
  const open = plan.decisions.filter((d) => d.status === 'undecided');
  const mvp = open.filter((d) => d.stage === 'mvp');
  const pool = mvp.length ? mvp : open;
  return [...pool].sort((a, b) => {
    const af = DECISION_META[a.id]?.featured === 'open' ? 0 : 1;
    const bf = DECISION_META[b.id]?.featured === 'open' ? 0 : 1;
    return af - bf || (a.n ?? 0) - (b.n ?? 0);
  });
}

/** Key decided architectural decisions for the "Decided" list in Technical (all 591 remain searchable). */
export function decidedHighlightsOf(plan: Plan): Row[] {
  const decided = plan.decisions.filter((d) => d.status === 'decided');
  const featured = decided.filter((d) => DECISION_META[d.id]?.featured === 'decided');
  return featured.length ? featured : decided.slice(0, 20);
}

/** Highlight features for a pillar card: built first, then curated highlights, then v0.1/remaining up to 4. */
export function pillarHighlights(pillar: PillarGroup): Row[] {
  const byId = new Map(pillar.features.map((f) => [f.id, f]));
  const picked: Row[] = [];
  const seen = new Set<string>();
  const add = (row: Row | undefined) => {
    if (!row || seen.has(row.id) || picked.length >= 4) return;
    seen.add(row.id);
    picked.push(row);
  };
  for (const row of pillar.features.filter((f) => f.status === 'built' || f.status === 'building')) add(row);
  for (const id of pillar.highlights) add(byId.get(id));
  for (const row of pillar.features.filter((f) => f.release === FIRST_RELEASE)) add(row);
  for (const row of pillar.features) add(row);
  return picked;
}

/** Top flagship features shown in the inline Map inspector for one part (built + v0.1 + curated, up to 6). */
export function partInspectorFeatures(part: PartSummary): Row[] {
  if (part.features.length <= 6) return part.features;
  const highlightSet = new Set(PILLAR_DEFS.flatMap((p) => p.highlights));
  const picked: Row[] = [];
  const seen = new Set<string>();
  const add = (row: Row) => {
    if (seen.has(row.id) || picked.length >= 6) return;
    seen.add(row.id);
    picked.push(row);
  };
  for (const row of part.features.filter((f) => f.status === 'built' || f.status === 'building')) add(row);
  for (const row of part.features.filter((f) => f.release === FIRST_RELEASE)) add(row);
  for (const row of part.features.filter((f) => highlightSet.has(f.id))) add(row);
  for (const row of part.features) add(row);
  return picked;
}

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

export function shortDate(iso: string): string {
  const match = /^(\d{4})-(\d{2})-(\d{2})/.exec(iso);
  if (!match) return '';
  return `${Number(match[3])} ${MONTHS[Number(match[2]) - 1]}`;
}

export function relativeTime(iso: string, now = Date.now()): string {
  const then = Date.parse(iso);
  if (Number.isNaN(then)) return '';
  const days = Math.floor((now - then) / 86_400_000);
  if (days <= 0) {
    const hours = Math.floor((now - then) / 3_600_000);
    if (hours <= 0) return 'just now';
    return hours === 1 ? '1 hour ago' : `${hours} hours ago`;
  }
  if (days === 1) return 'yesterday';
  if (days < 30) return `${days} days ago`;
  return shortDate(iso);
}
