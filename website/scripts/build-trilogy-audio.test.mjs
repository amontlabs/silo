import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { describe, it } from 'node:test';
import { fileURLToPath } from 'node:url';
import {
  alignLineSpans,
  boxcarEnvelope,
  cacheKeyForScene,
  formatDurationLabel,
  inspectMidClausePauses,
  makeFeltKeysBed,
  patchFilmModuleSource,
  splitTextForSubtitles,
  validateScriptsManifest,
} from './build-trilogy-audio.mjs';

const scriptsPath = join(fileURLToPath(new URL('.', import.meta.url)), 'trilogy-scripts.json');

describe('build-trilogy-audio helpers', () => {
  it('validates the committed trilogy-scripts.json manifest cleanly', () => {
    const manifest = JSON.parse(readFileSync(scriptsPath, 'utf8'));
    assert.deepEqual(validateScriptsManifest(manifest), []);
    assert.equal(manifest.voice.id, 'UrHwYe995WqRWGlA4spv');
    assert.equal(manifest.voice.model, 'eleven_v4');
  });

  it('rejects em-dashes and banned vocabulary in non-technical scripts', () => {
    const bad = {
      voice: { id: 'v', model: 'eleven_v4' },
      films: [
        {
          id: 'teaser',
          title: 'Test',
          audioFile: 't.m4a',
          scenes: [
            {
              id: 's1',
              title: 'S1',
              before: 0.3,
              after: 0.5,
              lines: ['A sandbox — with safe observability and root.'],
            },
          ],
        },
      ],
    };
    const errors = validateScriptsManifest(bad);
    assert.ok(errors.some((e) => e.includes('em-dash')));
    assert.ok(errors.some((e) => e.includes('banned vocabulary')));
    assert.ok(errors.some((e) => e.includes('"root"')));
  });

  it('flags mid-clause pauses without punctuation and ignores sentence breaks', () => {
    const text = 'Hello world. Next clause';
    const chars = [...text];
    const starts = chars.map((_, i) => i * 0.05);
    const ends = chars.map((_, i) => i * 0.05 + 0.04);
    // Insert a 0.5s pause after "world." (allowed) and a 0.4s pause after "Next" (mid-clause!)
    for (let i = 13; i < chars.length; i += 1) {
      starts[i] += 0.5;
      ends[i] += 0.5;
    }
    for (let i = 18; i < chars.length; i += 1) {
      starts[i] += 0.4;
      ends[i] += 0.4;
    }
    const bad = inspectMidClausePauses(
      { characters: chars, character_start_times_seconds: starts, character_end_times_seconds: ends },
      0.28,
    );
    assert.equal(bad.length, 1);
    assert.equal(bad[0].prev, 'Next');
    assert.equal(bad[0].next, 'clause');
  });

  it('splits long subtitle lines on sentence boundaries before commas', () => {
    const line =
      'People approve 95% of agent prompts until they stop reading, so they turn them off. Instructions get silently ignored.';
    const chunks = splitTextForSubtitles(line, 86);
    assert.equal(chunks.length, 2);
    assert.equal(chunks[0], 'People approve 95% of agent prompts until they stop reading, so they turn them off.');
    assert.equal(chunks[1], 'Instructions get silently ignored.');
  });

  it('aligns lines sequentially and generates deterministic cache keys', () => {
    const lines = ['Silo moves control outside.', 'Agents get their own computers.'];
    const spans = alignLineSpans(lines.join(' '), lines);
    assert.equal(spans.length, 2);
    assert.equal(spans[0].startIdx, 0);
    assert.equal(spans[1].startIdx, lines[0].length + 1);

    const voice = { id: 'UrHwYe995WqRWGlA4spv', model: 'eleven_v4', settings: { stability: 0.55 }, maxMidClauseGapSec: 0.28 };
    assert.equal(cacheKeyForScene(voice, 'hello'), cacheKeyForScene(voice, 'hello'));
    assert.notEqual(cacheKeyForScene(voice, 'hello'), cacheKeyForScene(voice, 'world'));
  });

  it('builds a normalized stereo felt-piano bed ducked by speech envelope', () => {
    const mask = new Float32Array(4800).fill(0);
    mask.fill(1, 1000, 3000);
    const env = boxcarEnvelope(mask, 240);
    assert.ok(env[2000] > 0.99);
    const bed = makeFeltKeysBed(env, 4800);
    assert.equal(bed.length, 4800 * 2);
    let maxVal = 0;
    for (const s of bed) maxVal = Math.max(maxVal, Math.abs(s));
    assert.ok(maxVal > 0 && maxVal <= 0.07);
    assert.equal(formatDurationLabel(91.2), '1:31');
    assert.equal(formatDurationLabel(172.4), '2:52');
  });

  it('patches *_TIMELINE and *_SUBTITLES without disturbing the rest of a film module', () => {
    const sample = `import { x } from './x';\n\nexport const TEASER_TIMELINE: TimelineData = {\n  title: 'Old',\n  scenes: [],\n  totalDuration: 1,\n  audioDuration: 1,\n};\n\nexport const TEASER_SUBTITLES: SubtitleCue[] = [\n  { index: 1, start: 0, end: 1, text: 'Old' },\n];\n\nexport const keepMe = true;\n`;
    const patched = patchFilmModuleSource(
      sample,
      'teaser',
      { title: 'New', scenes: [], totalDuration: 2, audioDuration: 2.5 },
      [{ index: 1, start: 0.2, end: 1.8, text: "It's new." }],
    );
    assert.match(patched, /title: 'New'/);
    assert.match(patched, /text: 'It\\'s new\.'/);
    assert.match(patched, /export const keepMe = true;/);
  });
});
