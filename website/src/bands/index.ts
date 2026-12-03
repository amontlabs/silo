// Wires the bands below the hero: the today / with Silo slider, the four primitives, and the core.

import { mountCompare } from './compare';
import { mountCore } from './core';
import { mountPrimitives } from './primitives';

function wireCompare(root: ParentNode) {
  const stage = root.querySelector<HTMLElement>('[data-compare]');
  const grip = root.querySelector<HTMLElement>('[data-compare-handle]');
  const modes = [...root.querySelectorAll<HTMLButtonElement>('[data-compare-modes] [data-split]')];
  if (!stage || !grip) return;
  let shownPct = -1;
  const band = mountCompare(stage, (s, gripY) => {
    stage.style.setProperty('--split', `${(s * 100).toFixed(3)}%`);
    stage.style.setProperty('--grip-y', `${Math.round(gripY)}px`);
    const pct = Math.round(s * 100);
    if (pct === shownPct) return;
    shownPct = pct;
    grip.setAttribute('aria-valuenow', String(pct));
    grip.setAttribute('aria-valuetext', pct >= 60 ? `Mostly today, ${pct}%` : pct <= 40 ? `Mostly with Silo, ${100 - pct}%` : 'Half today, half with Silo');
  });
  if (!band) return;
  stage.classList.add('is-live');
  const syncModes = () => {
    const s = band.split();
    modes.forEach((b) => b.setAttribute('aria-pressed', String(Math.abs(Number(b.dataset.split) - s) < 0.02)));
  };
  const fromPointer = (event: PointerEvent) => {
    const r = stage.getBoundingClientRect();
    band.setSplit((event.clientX - r.left) / Math.max(1, r.width), true);
    syncModes();
  };
  let dragging = false;
  stage.addEventListener('pointerdown', (event) => {
    if (event.button !== 0) return;
    dragging = true;
    stage.setPointerCapture?.(event.pointerId);
    stage.classList.add('is-dragging');
    fromPointer(event);
    grip.focus({ preventScroll: true });
  });
  stage.addEventListener('pointermove', (event) => {
    if (dragging) fromPointer(event);
  });
  const end = () => {
    dragging = false;
    stage.classList.remove('is-dragging');
  };
  stage.addEventListener('pointerup', end);
  stage.addEventListener('pointercancel', end);
  grip.addEventListener('keydown', (event) => {
    const s = band.split();
    const step = event.shiftKey ? 0.2 : 0.05;
    const next =
      event.key === 'ArrowLeft' || event.key === 'ArrowDown'
        ? s - step
        : event.key === 'ArrowRight' || event.key === 'ArrowUp'
          ? s + step
          : event.key === 'Home'
            ? 0
            : event.key === 'End'
              ? 1
              : null;
    if (next === null) return;
    event.preventDefault();
    band.setSplit(next);
    syncModes();
  });
  modes.forEach((b) =>
    b.addEventListener('click', () => {
      band.setSplit(Number(b.dataset.split));
      syncModes();
    }),
  );
}

function wirePrimitives(root: ParentNode) {
  const host = root.querySelector<HTMLElement>('[data-prim-canvas]');
  const tabs = [...root.querySelectorAll<HTMLButtonElement>('[data-prim]')];
  const panel = root.querySelector<HTMLElement>('#prim-panel');
  const desc = root.querySelector<HTMLElement>('[data-prim-desc]');
  if (!host || !tabs.length) return;
  const band = mountPrimitives(host);
  const choose = (k: number, focus = false) => {
    const active = Math.max(0, Math.min(tabs.length - 1, k));
    tabs.forEach((tab, i) => {
      const on = i === active;
      tab.classList.toggle('is-active', on);
      tab.setAttribute('aria-selected', String(on));
      tab.tabIndex = on ? 0 : -1;
    });
    if (focus) tabs[active].focus();
    panel?.setAttribute('aria-labelledby', tabs[active].id);
    // on phones the tabs show only their numbers; the chosen one's sentence sits under the canvas
    if (desc) desc.textContent = tabs[active].querySelector('.prim-body')?.textContent ?? '';
    band?.setState(active);
  };
  tabs.forEach((tab, i) => {
    tab.addEventListener('click', () => choose(i));
    tab.addEventListener('keydown', (event) => {
      const k =
        event.key === 'ArrowRight' || event.key === 'ArrowDown'
          ? (i + 1) % tabs.length
          : event.key === 'ArrowLeft' || event.key === 'ArrowUp'
            ? (i - 1 + tabs.length) % tabs.length
            : event.key === 'Home'
              ? 0
              : event.key === 'End'
                ? tabs.length - 1
                : null;
      if (k === null) return;
      event.preventDefault();
      choose(k, true);
    });
  });
  choose(0);
}

/** Mounts every live band of the home page that has a host in root. */
export function mountBands(root: ParentNode = document) {
  wireCompare(root);
  wirePrimitives(root);
  const core = root.querySelector<HTMLElement>('[data-core-canvas]');
  if (core) mountCore(core);
}
