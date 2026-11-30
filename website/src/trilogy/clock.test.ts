import { describe, expect, it } from 'vitest';
import { PlaybackClock } from './clock';

describe('PlaybackClock', () => {
  it('stays completely smooth at 120Hz even when audio.currentTime quantizes to 200ms steps', () => {
    const clock = new PlaybackClock();
    clock.reset(0);
    clock.step(0, 1, 0, true);

    const frameMs = 1000 / 120;
    const deltas: number[] = [];
    let prev = 0;

    for (let frame = 1; frame <= 240; frame++) {
      const now = frame * frameMs;
      const quantizedAudio = Math.floor(now / 200) * 0.2;
      const t = clock.step(now, 1, quantizedAudio, true);
      deltas.push((t - prev) * 1000);
      prev = t;
    }

    const minDt = Math.min(...deltas);
    const maxDt = Math.max(...deltas);
    expect(minDt).toBeGreaterThan(8.0);
    expect(maxDt).toBeLessThan(8.7);
    expect(maxDt - minDt).toBeLessThan(0.5);
  });

  it('converges genuine hardware audio clock skew gently without jumping backwards', () => {
    const clock = new PlaybackClock();
    clock.reset(0);
    clock.step(0, 1, 0, true);

    // Simulate audio hardware running 1.5% faster than rAF wall time
    let prev = 0;
    for (let frame = 1; frame <= 300; frame++) {
      const now = frame * (1000 / 60);
      const audioT = Math.floor((now * 1.015) / 100) * 0.1;
      const t = clock.step(now, 1, audioT, true);
      expect(t).toBeGreaterThanOrEqual(prev);
      expect((t - prev) * 1000).toBeLessThan(18);
      prev = t;
    }

    const trueAudioAt5s = 5 * 1.015;
    expect(Math.abs(clock.current() - trueAudioAt5s)).toBeLessThan(0.05);
  });

  it('re-anchors cleanly after a large discontinuity such as tab sleep', () => {
    const clock = new PlaybackClock();
    clock.reset(10);
    clock.step(1000, 1, 10, true);
    clock.step(1016, 1, 10.016, true);
    const recovered = clock.step(1032, 1, 12.5, true);
    expect(recovered).toBeCloseTo(12.5, 3);
  });

  it('holds visual time instead of racing ahead when audio stalls past 320ms', () => {
    const clock = new PlaybackClock();
    clock.reset(2);
    clock.step(0, 1, 2, true);
    for (let ms = 16; ms <= 600; ms += 16) {
      clock.step(ms, 1, 2, true);
    }
    // Stopped advancing around 2.32s instead of racing to 2.60s and snapping back
    expect(clock.current()).toBeLessThan(2.35);
    expect(clock.current()).toBeGreaterThan(2.28);
  });
});
