import { render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { Boundary } from './Boundary';
import type { BuildData } from './plan';

const DATA: BuildData = {
  parts: [{ id: 'engine', title: 'The engine', line: 'Runs VMs.' }],
  stages: [{ id: 'mvp', title: 'v0.1', line: 'First.' }],
  entries: [
    {
      id: 'engine-program-and-clients', kind: 'feature', part: 'engine', stage: 'mvp', position: 1,
      name: 'Engine program and clients', what: 'Runs.', needs: [], verdict: 'take', by: null,
      replaces: [], replacedBy: null, started: null, built: '2026-10-01', notes: false,
    },
    {
      id: 'engine-language', kind: 'decision', part: 'engine', stage: 'mvp', position: 2,
      name: 'What language?', what: 'Zig.', needs: [], verdict: 'take', by: null,
      replaces: [], replacedBy: null, started: null, built: null, notes: false,
    },
  ],
  properties: [],
  principles: [],
  hasMap: false,
};

function Boom(): never {
  throw new Error('render failed');
}

describe('Boundary.tsx', () => {
  it('renders a plain fallback list of features and decisions when a child throws', () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    try {
      render(
        <Boundary data={DATA}>
          <Boom />
        </Boundary>,
      );
      expect(screen.getByRole('heading', { name: 'Workshop' })).toBeInTheDocument();
      expect(screen.getByText('The engine')).toBeInTheDocument();
      expect(screen.getByText(/Engine program and clients/)).toBeInTheDocument();
      expect(screen.getByText(/What language\?/)).toBeInTheDocument();
    } finally {
      err.mockRestore();
    }
  });
});
