import { describe, expect, it } from 'vitest';
import { PlaybackClock } from './clock';

describe('PlaybackClock', () => {
  it('stays completely smooth at 120Hz even when audio.currentTime quantizes to 200ms steps', () => {
    const clock = new PlaybackClock();
    clock.reset(0, 0);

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
    clock.reset(0, 0);

    // Simulate audio hardware running 1.5% faster than performance.now()
    let prev = 0;
    for (let frame = 1; frame <= 300; frame++) {
      const now = frame * (1000 / 60);
      const audioT = Math.floor((now * 1.015) / 100) * 0.1;
      const t = clock.step(now, 1, audioT, true);
      expect(t).toBeGreaterThanOrEqual(prev);
      expect((t - prev) * 1000).toBeLessThan(18);
      prev = t;
    }

    // After 5 seconds of 1.5% skew, visual time stays tightly synced within 50ms
    const trueAudioAt5s = 5 * 1.015;
    expect(Math.abs(clock.current() - trueAudioAt5s)).toBeLessThan(0.05);
  });

  it('re-anchors cleanly after a large discontinuity such as tab sleep', () => {
    const clock = new PlaybackClock();
    clock.reset(10, 1000);
    clock.step(1016, 1, 10.016, true);
    const recovered = clock.step(1032, 1, 12.5, true);
    expect(recovered).toBeCloseTo(12.5, 3);
  });
});
