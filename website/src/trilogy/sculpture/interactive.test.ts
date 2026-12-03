import { describe, expect, it } from 'vitest';
import type { StagePointer } from '../types';
import { SwarmPointerState, reactSwarmToPointer } from './interactive';
import { Flex } from './membrane';
import { NP, evalSwarm, makeSeeds } from './swarm';

describe('idle swarm pointer interaction smoothness', () => {
  const cx = 720;
  const cy = 452;
  const R = 278;
  const controlPt = { x: cx + R + 140, y: cy };

  function measureSweep(path: (frame: number) => StagePointer | null, frames: number) {
    const seeds = makeSeeds(7);
    const state = new SwarmPointerState();
    const flex = new Flex();
    const xs = new Float32Array(NP);
    const ys = new Float32Array(NP);
    const baseX = new Float32Array(NP);
    const baseY = new Float32Array(NP);
    const prevX = new Float32Array(NP);
    const prevY = new Float32Array(NP);

    let maxParticleStep = 0;
    let maxBulgeStep = 0;
    let maxPullStep = 0;
    let maxOutsideDist = 0;
    let maxDisplacement = 0;
    let finalDisplacement = 0;
    let prevBulge = 0;
    let prevPull = 0;

    for (let f = 0; f < frames; f++) {
      const m = f / 60;
      const ptr = path(f);
      flex.reset(m);
      const frame = {
        cx,
        cy,
        R,
        phi: m * 0.56,
        phase: 0,
        flow: 0.062,
        lim: 0.965,
        band: 0.075,
        stretch: 1,
        offset: (a: number) => flex.at(a),
      };
      evalSwarm(seeds, frame, xs, ys);
      baseX.set(xs);
      baseY.set(ys);
      const rxn = reactSwarmToPointer(cx, cy, R, xs, ys, seeds, flex, ptr, controlPt, NP, state);
      const bulgeNow = flex.bulges.reduce((sum, b) => sum + Math.abs(b.amp), 0);

      let frameMaxDisp = 0;
      for (let i = 0; i < NP; i++) {
        const disp = Math.hypot(xs[i] - baseX[i], ys[i] - baseY[i]);
        if (disp > frameMaxDisp) frameMaxDisp = disp;
        const rr = Math.hypot(xs[i] - cx, ys[i] - cy);
        const maxR = R * 0.975 + flex.at(Math.atan2(ys[i] - cy, xs[i] - cx));
        if (rr > maxR) maxOutsideDist = Math.max(maxOutsideDist, rr - maxR);
        if (f > 0) {
          const step = Math.hypot(xs[i] - prevX[i], ys[i] - prevY[i]);
          if (step > maxParticleStep) maxParticleStep = step;
        }
        prevX[i] = xs[i];
        prevY[i] = ys[i];
      }
      maxDisplacement = Math.max(maxDisplacement, frameMaxDisp);
      finalDisplacement = frameMaxDisp;
      if (f > 0) {
        maxBulgeStep = Math.max(maxBulgeStep, Math.abs(bulgeNow - prevBulge));
        maxPullStep = Math.max(maxPullStep, Math.abs(rxn.outsidePull - prevPull));
      }
      prevBulge = bulgeNow;
      prevPull = rxn.outsidePull;
    }

    return { maxParticleStep, maxBulgeStep, maxPullStep, maxOutsideDist, maxDisplacement, finalDisplacement };
  }

  it('parts smoothly with zero teleports when the cursor sweeps across the swarm interior', () => {
    const res = measureSweep((f) => {
      const x = cx - 220 + (f / 90) * 440;
      return { x, y: cy, vx: 440 / 1.5, vy: 0, presence: 1 };
    }, 90);
    expect(res.maxDisplacement).toBeGreaterThan(14);
    expect(res.maxOutsideDist).toBeLessThanOrEqual(0.5);
    expect(res.maxParticleStep).toBeLessThan(6);
    expect(res.maxBulgeStep).toBeLessThan(1.0);
  });

  it('transitions continuously with zero jumps when the cursor crosses the membrane boundary', () => {
    const res = measureSweep((f) => {
      const u = f < 60 ? f / 60 : (120 - f) / 60;
      const x = cx + (R - 90) + u * 180;
      const vx = f < 60 ? 180 : -180;
      return { x, y: cy, vx, vy: 0, presence: 1 };
    }, 120);
    expect(res.maxDisplacement).toBeGreaterThan(14);
    expect(res.maxOutsideDist).toBeLessThanOrEqual(0.5);
    expect(res.maxParticleStep).toBeLessThan(6);
    expect(res.maxBulgeStep).toBeLessThan(1.0);
    expect(res.maxPullStep).toBeLessThan(0.12);
  });

  it('relaxes smoothly back to natural flow after the pointer leaves without snapping', () => {
    const res = measureSweep((f) => {
      if (f < 45) return { x: cx + 40, y: cy - 20, vx: 120, vy: 0, presence: 1 };
      return null;
    }, 150);
    expect(res.maxDisplacement).toBeGreaterThan(14);
    expect(res.maxParticleStep).toBeLessThan(6);
    expect(res.finalDisplacement).toBeLessThan(0.5);
  });
});
