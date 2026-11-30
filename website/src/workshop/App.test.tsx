import { resolve } from 'node:path';
import { render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { App } from './App';
import { api } from './api';
import { readBuildData } from './data';
import { memoryConfig } from './memory';
import type { LiveState } from './plan';

const REPOSITORY = resolve(process.cwd(), '..');
const REAL_DATA = readBuildData(REPOSITORY);

function liveState(): LiveState {
  return {
    repo: 'amontlabs/silo',
    fetchedAt: new Date().toISOString(),
    threads: {
      'engine-program-and-clients': 101,
      'linux-vm-engine': 102,
    },
    issues: {
      101: {
        kind: 'entry', entry: 'engine-program-and-clients', title: 'Engine program and clients',
        state: 'open', reason: null, up: 6, comments: 1, author: 'silo-workshop[bot]', bot: true,
        createdAt: '2026-11-01T10:00:00Z', closedAt: null,
      },
      102: {
        kind: 'entry', entry: 'linux-vm-engine', title: 'Linux VM engine',
        state: 'open', reason: null, up: 4, comments: 0, author: 'silo-workshop[bot]', bot: true,
        createdAt: '2026-11-02T10:00:00Z', closedAt: null,
      },
      201: {
        kind: 'suggestion', entry: null, title: 'Start a task from Slack',
        state: 'open', reason: null, up: 14, comments: 0, author: 'mara-k', bot: false,
        createdAt: '2026-11-10T10:00:00Z', closedAt: null,
      },
      202: {
        kind: 'technical', entry: null, title: 'Export OTel spans from boundary',
        state: 'open', reason: null, up: 9, comments: 0, author: 'lin-qi', bot: false,
        createdAt: '2026-11-12T10:00:00Z', closedAt: null,
      },
    },
  };
}

let origApi: typeof api;

beforeEach(() => {
  localStorage.clear();
  window.history.replaceState(null, '', '/workshop');
  document.cookie = 'workshop-hint=1; path=/';
  memoryConfig.on = false;
  origApi = { ...api };
  api.state = vi.fn(async () => liveState());
  api.me = vi.fn(async () => ({ login: 'alice', avatar: '' }));
  api.issue = vi.fn(async (n: number) => ({
    number: n,
    title: `Issue ${n}`,
    body: n === 201 ? 'Trigger a fork from Slack.' : '',
    url: `https://github.com/amontlabs/silo/issues/${n}`,
    up: 6,
    comments: n === 101 ? [{ id: 501, author: 'bob', avatar: '', bot: false, createdAt: '2026-11-15T10:00:00Z', text: 'Great foundation.', up: 2 }] : [],
  }));
  api.myVote = vi.fn(async () => ({ on: false, comments: [] }));
  api.vote = vi.fn(async () => ({ up: 7, n: 101 }));
  api.comment = vi.fn(async () => ({ comments: 2, id: 502, n: 101 }));
  api.commentVote = vi.fn(async () => ({ up: 3 }));
  api.suggest = vi.fn(async (_title, _text, kind) => ({ number: kind === 'technical' ? 302 : 301, kind }));
  api.logout = vi.fn(async () => ({}));
});

afterEach(() => {
  Object.assign(api, origApi);
  memoryConfig.on = true;
  document.cookie = 'workshop-hint=; expires=Thu, 01 Jan 1970 00:00:00 GMT; path=/';
  vi.restoreAllMocks();
});

describe('Workshop App', () => {
  it('renders the planar Map view, switches inspected parts, expands a feature, and supports voting & commenting', async () => {
    const user = userEvent.setup();
    render(<App data={REAL_DATA} accountSlot={false} loadNotes={async () => ({ 'engine-program-and-clients': 'Engine notes text.' })} />);

    expect(screen.getByRole('heading', { name: 'Workshop' })).toBeInTheDocument();
    expect(screen.getByRole('img', { name: /Silo spatial architecture map/i })).toBeInTheDocument();

    // Default inspector shows The engine and its built feature.
    const inspector = document.querySelector('.ws-inspector') as HTMLElement;
    expect(within(inspector).getByRole('heading', { name: 'The engine' })).toBeInTheDocument();

    // Click the built feature inside the inspector to open details + comments + notes.
    await user.click(within(inspector).getByRole('button', { name: /The engine and the programs that follow it/ }));
    await waitFor(() => expect(screen.getByText('Great foundation.')).toBeInTheDocument());

    // Vote and comment on the feature.
    const detail = inspector.querySelector('.ws-insp-detail') as HTMLElement;
    const voteBtn = within(detail).getByRole('button', { name: /^Vote \(/ });
    await user.click(voteBtn);
    await waitFor(() => expect(api.vote).toHaveBeenCalledWith({ entry: 'engine-program-and-clients' }, true));

    const input = within(detail).getByPlaceholderText('Add a comment on this feature…');
    await user.type(input, 'Looks super clean!');
    await user.click(within(detail).getByRole('button', { name: 'Comment' }));
    await waitFor(() => expect(api.comment).toHaveBeenCalledWith({ entry: 'engine-program-and-clients' }, 'Looks super clean!'));

    // Click another block on the SVG map (The boundary) to switch the inspector.
    const boundaryNode = document.querySelector('.ws-map-svg [data-part="boundary"]') as Element;
    await user.click(boundaryNode);
    expect(within(document.querySelector('.ws-inspector') as HTMLElement).getByRole('heading', { name: 'The boundary' })).toBeInTheDocument();
  });

  it('switches to Features view with 6 product pillars, drill-down, v0.1 release lens, search, and proposals', async () => {
    const user = userEvent.setup();
    render(<App data={REAL_DATA} accountSlot={false} />);

    await user.click(screen.getByRole('tab', { name: 'Features' }));

    // 6 visual pillars in Full product view.
    expect(document.querySelectorAll('.ws-pillar')).toHaveLength(6);
    expect(screen.getByText('Isolated computers & agents')).toBeInTheDocument();
    expect(screen.getByText('Boundary, network & secrets')).toBeInTheDocument();
    await waitFor(() => expect(screen.getByText('Start a task from Slack')).toBeInTheDocument());

    // Switch to v0.1 lens.
    await user.click(screen.getByRole('button', { name: /^v0\.1 \(/ }));
    expect(screen.getByRole('heading', { name: /v0\.1 · First release/ })).toBeInTheDocument();

    // Search across features.
    await user.type(screen.getByLabelText('Search features'), 'checkpoint');
    expect(screen.getByRole('heading', { name: /for “checkpoint”/ })).toBeInTheDocument();
  });

  it('switches to Technical view with 4 stack cards, Guarantees filter with GitHub code links, and Decisions search', async () => {
    const user = userEvent.setup();
    render(<App data={REAL_DATA} accountSlot={false} />);

    await user.click(screen.getByRole('tab', { name: 'Technical' }));

    expect(document.querySelectorAll('.ws-stack-card')).toHaveLength(4);
    expect(screen.getByRole('heading', { name: 'Guarantees' })).toBeInTheDocument();
    expect(document.querySelectorAll('.ws-code-pill').length).toBeGreaterThan(0);

    // Toggle Guarantees to Not yet.
    await user.click(screen.getByRole('button', { name: /^Not yet \(/ }));
    expect(document.querySelectorAll('.ws-lrow.is-unval').length).toBeGreaterThan(0);

    // Switch Decisions to Proposed and verify workshop:technical proposal appears.
    await user.click(screen.getByRole('button', { name: /^Proposed \(/ }));
    await waitFor(() => expect(screen.getByText('Export OTel spans from boundary')).toBeInTheDocument());

    // Search across all decisions in plan/.
    await user.type(screen.getByLabelText('Search all technical decisions'), 'libkrun');
    expect(screen.getByText('Linux VM engine')).toBeInTheDocument();
  });

  it('submits both a feature proposal and a technical proposal via the + Propose drawer', async () => {
    const user = userEvent.setup();
    render(<App data={REAL_DATA} accountSlot={false} />);
    await waitFor(() => expect(api.me).toHaveBeenCalled());

    const head = document.querySelector('.ws-head') as HTMLElement;

    // Submit a Feature proposal.
    await user.click(within(head).getByRole('button', { name: '+ Propose' }));
    await user.type(screen.getByPlaceholderText('Name the feature'), 'Linear issue trigger');
    await user.type(screen.getByPlaceholderText('What should it do, and why?'), 'Start a fork from a Linear ticket.');
    await user.click(screen.getByRole('button', { name: 'Submit proposal' }));

    await waitFor(() => expect(api.suggest).toHaveBeenCalledWith('Linear issue trigger', 'Start a fork from a Linear ticket.', 'suggestion'));
    await waitFor(() => expect(screen.getByText('Linear issue trigger')).toBeInTheDocument());

    // Submit a Technical proposal.
    await user.click(within(head).getByRole('button', { name: '+ Propose' }));
    await user.click(screen.getByRole('button', { name: /^Technical$/ }));
    await user.type(screen.getByPlaceholderText(/Technical question/), 'Deterministic clock fuzzing');
    await user.click(screen.getByRole('button', { name: 'Submit proposal' }));

    await waitFor(() => expect(api.suggest).toHaveBeenCalledWith('Deterministic clock fuzzing', '', 'technical'));
    await waitFor(() => expect(screen.getByText('Deterministic clock fuzzing')).toBeInTheDocument());
  });
});
