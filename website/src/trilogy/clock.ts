/**
 * Monotonic, jitter-free playback clock for 60/120Hz visual animation synced to HTMLAudioElement.
 *
 * Browsers quantize `audio.currentTime` in coarse steps (40-250ms). Treating an unchanged
 * `audio.currentTime` as drift pulls visual time backwards between ticks and snaps forward
 * on each step. This clock advances strictly on monotonic `performance.now()` deltas and only
 * inspects `audioTime` when the browser actually emits a fresh audio timestamp, applying a
 * gentle +/-3% slew (imperceptible to the eye) for genuine hardware clock drift.
 */
export class PlaybackClock {
  private time = 0;
  private lastPerfNow = 0;
  private lastAudioSample = Number.NaN;
  private slew = 1;

  reset(t: number, now: number): void {
    this.time = t;
    this.lastPerfNow = now;
    this.lastAudioSample = Number.NaN;
    this.slew = 1;
  }

  current(): number {
    return this.time;
  }

  step(now: number, rate: number, audioTime: number | null, advancing: boolean): number {
    if (!advancing) {
      this.lastPerfNow = now;
      if (audioTime !== null && Number.isFinite(audioTime)) {
        this.time = audioTime;
        this.lastAudioSample = audioTime;
      }
      this.slew = 1;
      return this.time;
    }

    const dtSec = Math.min(0.05, Math.max(0, (now - this.lastPerfNow) / 1000));
    this.lastPerfNow = now;
    this.time += dtSec * rate * this.slew;

    if (audioTime !== null && Number.isFinite(audioTime) && audioTime !== this.lastAudioSample) {
      const firstSample = Number.isNaN(this.lastAudioSample);
      this.lastAudioSample = audioTime;
      const drift = audioTime - this.time;
      if (Math.abs(drift) > 0.35 || (firstSample && Math.abs(drift) > 0.12)) {
        // Real discontinuity: sleep/wake, stall recovery, or initial decode offset
        this.time = audioTime;
        this.slew = 1;
      } else if (Math.abs(drift) > 0.025) {
        // Imperceptible +/-3% slew to smoothly close genuine clock skew
        this.slew = Math.max(0.97, Math.min(1.03, 1 + drift * 0.6));
      } else {
        this.slew = 1;
      }
    }

    return this.time;
  }
}
