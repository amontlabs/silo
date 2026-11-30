// The planar spatial map of Silo: 13 parts across OUTSIDE (Mac), INSIDE (Isolated VMs),
// THE BOUNDARY spine, WORLD, and the Verification bedrock.

export const SILO_MAP_PARTS = [
  'views',
  'engine',
  'extensions',
  'opinions',
  'record',
  'rules',
  'computers',
  'agent-programs',
  'going-back',
  'recipes',
  'traffic',
  'boundary',
  'checking',
] as const;

export type SiloMapPartId = (typeof SILO_MAP_PARTS)[number];

/** True when a plan contains every part drawn on Silo's spatial architecture map. */
export function hasSiloMap(partIds: readonly string[]): boolean {
  const set = new Set(partIds);
  return SILO_MAP_PARTS.every((id) => set.has(id));
}

/** Compact role phrases shown inside each node of the spatial map (and mobile cards). */
export const MAP_ROLES: Readonly<Record<string, string>> = {
  views: 'Mac app, CLI & receipts',
  engine: 'Zig core & single API',
  extensions: 'Spend, guards, own VMs',
  opinions: 'Classifiers kept apart',
  record: 'Immutable outside facts',
  rules: 'Allow/deny · pauses',
  computers: 'macOS & Linux VMs · Desktops',
  'agent-programs': 'Claude, Codex, SSH, T3 Code',
  'going-back': 'Auto CoW checkpoints & forks',
  recipes: 'Plain-text VM setups & runs',
  traffic: 'LLM calls & tools',
  boundary: 'Network & wire secret swap',
  checking: 'TLA+ · Zig sim · Hostile',
};
