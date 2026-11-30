/**
 * Monotonic, jitter-free playback clock for 60/120Hz visual animation synced to HTMLAudioElement.
 *
 * Browsers quantize `audio.currentTime` in coarse steps (20-250ms). Treating an unchanged
 * `audio.currentTime` as drift pulls visual time backwards between ticks and snaps forward
 * on each step. This clock advances strictly on monotonic `requestAnimationFrame` deltas and
 * only inspects `audioTime` when the browser actually emits a fresh audio timestamp, applying
 * a gentle +/-3% slew (imperceptible to the eye) for genuine hardware clock drift.
 */
export class PlaybackClock {
  private time = 0;
  private lastRafNow = Number.NaN;
  private lastAudioSample = Number.NaN;
  private lastAudioChangeNow = Number.NaN;
  private slew = 1;

  reset(t: number): void {
    this.time = t;
    this.lastRafNow = Number.NaN;
    this.lastAudioSample = Number.NaN;
    this.lastAudioChangeNow = Number.NaN;
    this.slew = 1;
  }

  current(): number {
    return this.time;
  }

  step(now: number, rate: number, audioTime: number | null, advancing: boolean): number {
    if (!advancing) {
      this.lastRafNow = now;
      if (audioTime !== null && Number.isFinite(audioTime)) {
        this.time = audioTime;
        this.lastAudioSample = audioTime;
        this.lastAudioChangeNow = now;
      }
      this.slew = 1;
      return this.time;
    }

    if (Number.isNaN(this.lastRafNow)) {
      this.lastRafNow = now;
      if (audioTime !== null && Number.isFinite(audioTime)) {
        this.lastAudioSample = audioTime;
        this.lastAudioChangeNow = now;
      }
      return this.time;
    }

    const dtSec = Math.min(0.05, Math.max(0, (now - this.lastRafNow) / 1000));
    this.lastRafNow = now;

    // Guard against CoreAudio/Bluetooth startup stall: if audioTime hasn't changed for >320ms,
    // wait calmly instead of racing ahead and snapping backward once audio outputs.
    const audioStalled =
      audioTime !== null &&
      Number.isFinite(audioTime) &&
      audioTime === this.lastAudioSample &&
      !Number.isNaN(this.lastAudioChangeNow) &&
      now - this.lastAudioChangeNow > 320;

    if (!audioStalled) {
      this.time += dtSec * rate * this.slew;
    }

    if (audioTime !== null && Number.isFinite(audioTime) && audioTime !== this.lastAudioSample) {
      const firstSample = Number.isNaN(this.lastAudioSample);
      this.lastAudioSample = audioTime;
      this.lastAudioChangeNow = now;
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
