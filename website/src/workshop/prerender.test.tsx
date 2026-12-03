import { resolve } from 'node:path';
import { act, render } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { App } from './App';
import { readBuildData } from './data';
import { inject, prerender } from './prerender';

const REPOSITORY = resolve(process.cwd(), '..');
const realData = readBuildData(REPOSITORY);

afterEach(() => {
  vi.restoreAllMocks();
});

describe('prerender.tsx', () => {
  it('renders the real Silo plan into root, account, and noscript markup matching initial client render', () => {
    const out = prerender(realData);
    expect(out.root).toContain('Workshop');
    expect(out.root).toContain('ws-map-svg');
    expect(out.root).toContain('>boundary</text>');
    expect(out.account).toContain('/api/workshop/login?return=%2Fworkshop');
    expect(out.noscript).toContain('Guarantees');

    // Verify client first render (pending API) produces valid matching landmarks.
    vi.spyOn(globalThis, 'fetch').mockImplementation(() => new Promise(() => {}));
    const { container } = render(<App data={realData} accountSlot={false} />);
    expect(container.querySelector('.ws-map-svg')).not.toBeNull();
    expect(container.querySelector('.ws-inspector')).not.toBeNull();
  });

  it('injects markup into the template and rejects templates missing required containers', () => {
    const template = '<div class="ws-account-slot" id="workshop-account"></div><div id="workshop-root"></div><noscript id="workshop-noscript"></noscript>';
    const parts = prerender({ parts: [], stages: [], entries: [], properties: [], principles: [], hasMap: false });
    const built = inject(template, parts);
    expect(built).toContain('id="workshop-root" data-prerendered');
    expect(built).toContain('id="workshop-account" data-prerendered');
    expect(built).toContain('ws-noscript');
    expect(() => inject('<main></main>', parts)).toThrow(/must hold/);
  });

  it('handles an empty plan cleanly without crashing', () => {
    const empty = { parts: [], stages: [], entries: [], properties: [], principles: [], hasMap: false };
    const out = prerender(empty);
    expect(out.root).toContain('Workshop');
    act(() => {
      render(<App data={empty} accountSlot={false} />);
    });
  });
});
