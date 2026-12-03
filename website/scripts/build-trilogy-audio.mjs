#!/usr/bin/env node
// Synthesize and master Silo's trilogy narration tracks with ElevenLabs (Simone · eleven_v4),
// producing stereo 48 kHz AAC (.m4a) tracks with a ducked felt-piano bed plus exact character-level
// scene/line/subtitle timings.
//
// Usage:
//   node scripts/build-trilogy-audio.mjs [overview|architecture|announcement ...]
//     [--key-file <path>]       Read ElevenLabs API key from file (falls back to ELEVENLABS_API_KEY)
//     [--scripts <path>]        Override trilogy-scripts.json path
//     [--cache-dir <dir>]       Per-scene content-hash cache (default: $TMPDIR/silo-trilogy-audio-cache)
//     [--timings-out <path>]    Optional JSON manifest output path
//     [--sync-ts]               Rewrite *_TIMELINE and *_SUBTITLES in src/trilogy/films/<id>.ts
//     [--no-cache]              Ignore cached takes and re-synthesize
//     [--dry-run]               Validate scripts and inspect cache status without calling ElevenLabs

import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { mkdir, readFile, stat, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { spawn } from 'node:child_process';

const websiteDir = fileURLToPath(new URL('..', import.meta.url));
const DEFAULT_SCRIPTS_PATH = join(websiteDir, 'scripts', 'trilogy-scripts.json');
const AUDIO_DIR = join(websiteDir, 'public', 'audio');
const FILMS_SRC_DIR = join(websiteDir, 'src', 'trilogy', 'films');

export const OUT_RATE = 48000;
const FORMAT_PREFERENCE = ['pcm_48000', 'pcm_44100', 'mp3_44100_192', 'mp3_44100_128'];
const VOICE_FILTER =
  `aresample=${OUT_RATE}:filter_size=64,` +
  'highpass=f=90:poles=2,' +
  'equalizer=f=140:t=q:w=1.2:g=-2.0,' +
  'deesser=i=0.45:m=0.55:f=0.55:s=o,' +
  'acompressor=threshold=-18dB:ratio=2.2:attack=5:release=60:makeup=1.5,' +
  'alimiter=limit=-1.2dB:attack=5:release=50';

const BANNED_COPY_RE =
  /sandbox|\bsafe\b|\bsecure\b|\bproven\b|dashboard|monitor|observab|operating system for agents/i;

export function round4(n) {
  return Math.round(n * 10000) / 10000;
}

export function formatDurationLabel(seconds) {
  const total = Math.round(seconds);
  const mins = Math.floor(total / 60);
  const secs = total % 60;
  return `${mins}:${String(secs).padStart(2, '0')}`;
}

export function validateScriptsManifest(manifest) {
  const errors = [];
  if (!manifest?.voice?.id || !manifest?.voice?.model) {
    errors.push('Missing voice.id or voice.model in scripts manifest.');
  }
  if (!Array.isArray(manifest?.films) || manifest.films.length === 0) {
    errors.push('Manifest must declare at least one film.');
    return errors;
  }
  for (const film of manifest.films) {
    if (!film.id || !film.title || !film.audioFile || !Array.isArray(film.scenes)) {
      errors.push(`Film entry is missing required fields: ${JSON.stringify(film.id)}`);
      continue;
    }
    for (const sc of film.scenes) {
      if (!sc.id || !sc.title || !Array.isArray(sc.lines)) {
        errors.push(`${film.id}: scene missing id, title, or lines.`);
        continue;
      }
      for (const [li, line] of sc.lines.entries()) {
        if (/[—–]/.test(line)) {
          errors.push(`${film.id}/${sc.id}[${li}]: em-dash or en-dash forbidden in narration ("${line.slice(0, 60)}...")`);
        }
        if (film.id !== 'architecture') {
          const banned = line.match(BANNED_COPY_RE);
          if (banned) {
            errors.push(`${film.id}/${sc.id}[${li}]: banned vocabulary "${banned[0]}" in "${line.slice(0, 60)}..."`);
          }
          if (/\broot\b/i.test(line)) {
            errors.push(`${film.id}/${sc.id}[${li}]: avoid "root" in non-technical narration ("${line.slice(0, 60)}...")`);
          }
        }
      }
    }
  }
  return errors;
}

/** Return awkward mid-clause word gaps exceeding maxGapSec where the previous word has no terminal punctuation. */
export function inspectMidClausePauses(alignment, maxGapSec = 0.28) {
  const chars = alignment.characters ?? [];
  const starts = alignment.character_start_times_seconds ?? [];
  const ends = alignment.character_end_times_seconds ?? [];
  const text = chars.join('');
  const words = [];
  let i = 0;
  while (i < chars.length) {
    while (i < chars.length && /\s/.test(chars[i])) i += 1;
    if (i >= chars.length) break;
    let j = i;
    while (j < chars.length && !/\s/.test(chars[j])) j += 1;
    words.push({
      word: text.slice(i, j),
      start: Number(starts[i]),
      end: Number(ends[j - 1]),
    });
    i = j;
  }

  const bad = [];
  for (let k = 0; k < words.length - 1; k += 1) {
    const w1 = words[k];
    const w2 = words[k + 1];
    if (/[.,;:?!]$/.test(w1.word)) continue;
    const gap = w2.start - w1.end;
    if (gap > maxGapSec) {
      bad.push({ gap, prev: w1.word, next: w2.word });
    }
  }
  return bad;
}

/** Split a single sentence (or clause) cleanly on punctuation/commas, never em-dashes. */
function splitLongSentence(text, maxChars) {
  if (text.length <= maxChars) return [text];
  const mid = Math.floor(text.length / 2);
  const candidates = [];
  for (const m of text.matchAll(/([;:,])\s+/g)) {
    const pos = (m.index ?? 0) + m[0].length;
    if (pos >= 18 && pos <= text.length - 16) {
      const weight = /[;:]/.test(m[1]) ? 0 : 14;
      candidates.push({ score: Math.abs(pos - mid) + weight, pos });
    }
  }
  let splitAt;
  if (candidates.length > 0) {
    candidates.sort((a, b) => a.score - b.score);
    splitAt = candidates[0].pos;
  } else {
    const sp = text.lastIndexOf(' ', mid + 10);
    splitAt = sp > 12 ? sp + 1 : mid;
  }
  const a = text.slice(0, splitAt).trim();
  const b = text.slice(splitAt).trim();
  if (!a || !b) return [text];
  return [...splitLongSentence(a, maxChars), ...splitLongSentence(b, maxChars)];
}

/** Split a narration line cleanly on sentence boundaries first, then commas (never em-dashes). */
export function splitTextForSubtitles(text, maxChars = 86) {
  if (text.length <= maxChars) return [text];
  const sentences = text.split(/(?<=[.?!])\s+/).filter(Boolean);
  if (sentences.length > 1) {
    const grouped = [];
    let current = '';
    for (const s of sentences) {
      if (!current) {
        current = s;
      } else if (current.length + 1 + s.length <= maxChars) {
        current = `${current} ${s}`;
      } else {
        grouped.push(current);
        current = s;
      }
    }
    if (current) grouped.push(current);
    return grouped.flatMap((chunk) => splitLongSentence(chunk, maxChars));
  }
  return splitLongSentence(text, maxChars);
}

/** Locate each line inside the character alignment string (exact first, then whitespace-normalized fallback). */
export function alignLineSpans(alnStr, lines) {
  const spans = [];
  let pos = 0;
  for (const line of lines) {
    const exact = alnStr.indexOf(line, pos);
    if (exact >= 0) {
      spans.push({ startIdx: exact, endIdx: exact + line.length, text: line });
      pos = exact + line.length;
      continue;
    }
    // Fallback: match ignoring minor whitespace differences.
    const tokens = line.trim().split(/\s+/);
    const first = alnStr.indexOf(tokens[0], pos);
    if (first < 0) {
      throw new Error(`Could not align line in ElevenLabs alignment: "${line.slice(0, 60)}"`);
    }
    let cur = first + tokens[0].length;
    for (let t = 1; t < tokens.length; t += 1) {
      const nxt = alnStr.indexOf(tokens[t], cur);
      if (nxt < 0) {
        throw new Error(`Could not align token "${tokens[t]}" in line: "${line.slice(0, 60)}"`);
      }
      cur = nxt + tokens[t].length;
    }
    spans.push({ startIdx: first, endIdx: cur, text: line });
    pos = cur;
  }
  return spans;
}

/** O(N) moving average matching numpy.convolve(mask, ones(win)/win, mode='same'). */
export function boxcarEnvelope(mask, win) {
  const n = mask.length;
  const out = new Float32Array(n);
  if (n === 0 || win <= 0) return out;
  const halfLeft = Math.floor((win - 1) / 2);
  const prefix = new Float64Array(n + 1);
  for (let i = 0; i < n; i += 1) {
    prefix[i + 1] = prefix[i] + mask[i];
  }
  for (let i = 0; i < n; i += 1) {
    const lo = Math.max(0, i - halfLeft);
    const hi = Math.min(n, lo + win);
    out[i] = (prefix[hi] - prefix[lo]) / win;
  }
  return out;
}

/** Warm stereo felt-piano chord bed ducked smoothly underneath Simone's voice. */
export function makeFeltKeysBed(speechEnv, rate = OUT_RATE) {
  const n = speechEnv.length;
  const left = new Float64Array(n);
  const right = new Float64Array(n);
  const chords = [
    [[146.83, 0.28, -0.15], [220.0, 0.24, 0.15], [277.18, 0.18, -0.25], [329.63, 0.16, 0.25], [369.99, 0.12, 0.0]],
    [[123.47, 0.28, 0.15], [185.0, 0.22, -0.2], [220.0, 0.2, 0.2], [277.18, 0.14, -0.15], [293.66, 0.15, 0.1]],
    [[98.0, 0.26, -0.18], [146.83, 0.24, 0.18], [185.0, 0.18, -0.22], [220.0, 0.18, 0.22], [246.94, 0.14, 0.0]],
    [[110.0, 0.26, 0.16], [164.81, 0.22, -0.16], [185.0, 0.16, 0.22], [220.0, 0.18, -0.12], [293.66, 0.14, 0.05]],
  ];

  const stepSec = 4.6;
  const totalSec = n / rate;
  const noteCap = Math.floor(5.4 * rate);
  const twoPi = 2 * Math.PI;
  let ci = 0;
  for (let onset = 0.15; onset < totalSec; onset += stepSec, ci += 1) {
    const chord = chords[ci % chords.length];
    for (let ni = 0; ni < chord.length; ni += 1) {
      const [freq, amp, pan] = chord[ni];
      const i0 = Math.floor((onset + ni * 0.032) * rate);
      const noteLen = Math.min(n - i0, noteCap);
      if (noteLen <= 0) continue;
      const panL = Math.cos(((pan + 1) * Math.PI) / 4);
      const panR = Math.sin(((pan + 1) * Math.PI) / 4);
      const w1 = (twoPi * freq) / rate;
      const w2 = (twoPi * 2 * freq) / rate;
      const invAttack = 1 / (0.035 * rate);
      const invDecay = 1 / (2.2 * rate);
      const invHarm = 1 / (0.85 * rate);
      for (let k = 0; k < noteLen; k += 1) {
        const attack = 1 - Math.exp(-k * invAttack);
        const decay = Math.exp(-k * invDecay);
        const harm = 0.18 * Math.exp(-k * invHarm) * Math.sin(w2 * k + 0.3);
        const sig = amp * attack * decay * (Math.sin(w1 * k) + harm);
        left[i0 + k] += sig * panL;
        right[i0 + k] += sig * panR;
      }
    }
  }

  let peak = 1e-9;
  for (let i = 0; i < n; i += 1) {
    const al = Math.abs(left[i]);
    const ar = Math.abs(right[i]);
    if (al > peak) peak = al;
    if (ar > peak) peak = ar;
  }

  const fadeInN = Math.min(n, Math.floor(0.5 * rate));
  const fadeOutN = Math.min(n, Math.floor(2.6 * rate));
  const stereo = new Float32Array(n * 2);
  const invPeak = 1 / peak;
  for (let i = 0; i < n; i += 1) {
    let env = 1;
    if (i < fadeInN) {
      const s = Math.sin((i / Math.max(1, fadeInN - 1)) * (Math.PI / 2));
      env *= s * s;
    }
    if (i >= n - fadeOutN) {
      const j = i - (n - fadeOutN);
      const c = Math.cos((j / Math.max(1, fadeOutN - 1)) * (Math.PI / 2));
      env *= c * c;
    }
    const gain = invPeak * env * (0.064 - 0.034 * speechEnv[i]);
    stereo[i * 2] = left[i] * gain;
    stereo[i * 2 + 1] = right[i] * gain;
  }
  return stereo;
}

export function cacheKeyForScene(voice, text) {
  const sig = JSON.stringify({
    g: voice.maxMidClauseGapSec,
    m: voice.model,
    s: voice.settings,
    t: text,
    v: voice.id,
  });
  return createHash('sha256').update(sig, 'utf8').digest('hex').slice(0, 20);
}

function runProcessCapture(bin, args, inputBuffer = null) {
  return new Promise((res, rej) => {
    const child = spawn(bin, args, { stdio: ['pipe', 'pipe', 'pipe'] });
    const outChunks = [];
    const errChunks = [];
    child.stdout.on('data', (chunk) => outChunks.push(chunk));
    child.stderr.on('data', (chunk) => errChunks.push(chunk));
    child.on('error', rej);
    child.on('exit', (code) => {
      if (code === 0) {
        res(Buffer.concat(outChunks));
      } else {
        rej(new Error(`${bin} exited ${code}: ${Buffer.concat(errChunks).toString('utf8').trim()}`));
      }
    });
    if (inputBuffer) {
      child.stdin.end(inputBuffer);
    } else {
      child.stdin.end();
    }
  });
}

async function decodeAndMasterMono(rawBuffer, fmt) {
  const args = ['-y', '-loglevel', 'error'];
  if (fmt.startsWith('pcm_')) {
    const inRate = fmt.split('_')[1];
    args.push('-f', 's16le', '-ar', inRate, '-ac', '1', '-i', 'pipe:0');
  } else {
    args.push('-f', 'mp3', '-i', 'pipe:0');
  }
  args.push('-ac', '1', '-af', VOICE_FILTER, '-f', 'f32le', '-c:a', 'pcm_f32le', 'pipe:1');
  const pcmBuf = await runProcessCapture('ffmpeg', args, rawBuffer);
  // Copy into an aligned Float32Array view.
  const copy = new Uint8Array(pcmBuf.byteLength);
  copy.set(pcmBuf);
  return new Float32Array(copy.buffer);
}

async function encodeStereoM4a(stereoFloat32, outPath) {
  const bytes = Buffer.from(stereoFloat32.buffer, stereoFloat32.byteOffset, stereoFloat32.byteLength);
  const args = [
    '-y',
    '-loglevel', 'error',
    '-f', 'f32le',
    '-ar', String(OUT_RATE),
    '-ac', '2',
    '-i', 'pipe:0',
    '-af', 'alimiter=limit=-1.2dB:attack=5:release=60',
    '-ac', '2',
    '-ar', String(OUT_RATE),
    '-c:a', 'aac',
    '-b:a', '192k',
    '-movflags', '+faststart',
    outPath,
  ];
  await runProcessCapture('ffmpeg', args, bytes);
}

async function probeDuration(filePath) {
  const out = await runProcessCapture('ffprobe', [
    '-v', 'error',
    '-show_entries', 'format=duration',
    '-of', 'default=noprint_wrappers=1:nokey=1',
    filePath,
  ]);
  return round4(Number.parseFloat(out.toString('utf8').trim()));
}

function formatTsLiteral(value, indent = 0) {
  const pad = ' '.repeat(indent);
  const next = ' '.repeat(indent + 2);
  if (value === null) return 'null';
  if (typeof value === 'number' || typeof value === 'boolean') return String(value);
  if (typeof value === 'string') {
    return `'${value.replace(/\\/g, '\\\\').replace(/'/g, "\\'")}'`;
  }
  if (Array.isArray(value)) {
    if (value.length === 0) return '[]';
    const items = value.map((item) => `${next}${formatTsLiteral(item, indent + 2)},`).join('\n');
    return `[\n${items}\n${pad}]`;
  }
  const entries = Object.entries(value).map(([k, v]) => `${next}${k}: ${formatTsLiteral(v, indent + 2)},`).join('\n');
  return `{\n${entries}\n${pad}}`;
}

/** Rewrite the exported *_TIMELINE and *_SUBTITLES blocks in a film module without touching the rest of the file. */
export function patchFilmModuleSource(source, filmId, timeline, subtitles) {
  const prefix = filmId.toUpperCase();
  const re = new RegExp(
    `export const ${prefix}_TIMELINE: TimelineData = [\\s\\S]*?export const ${prefix}_SUBTITLES: SubtitleCue\\[\\] = \\[[\\s\\S]*?\\n\\];`,
  );
  if (!re.test(source)) {
    throw new Error(`Could not locate ${prefix}_TIMELINE / ${prefix}_SUBTITLES exports in film module.`);
  }
  const replacement =
    `export const ${prefix}_TIMELINE: TimelineData = ${formatTsLiteral(timeline)};\n\n` +
    `export const ${prefix}_SUBTITLES: SubtitleCue[] = ${formatTsLiteral(subtitles)};`;
  return source.replace(re, () => replacement);
}

function createElevenLabsClient(apiKey, voice) {
  let selectedFormat = null;
  let usePrevReqIds = true;

  async function callScene(text, prevReqIds, prevText, nextText) {
    const fmts = selectedFormat ? [selectedFormat] : FORMAT_PREFERENCE;
    let lastErr = null;
    for (const fmt of fmts) {
      const url = `https://api.elevenlabs.io/v1/text-to-speech/${voice.id}/with-timestamps?output_format=${fmt}`;
      const attempts = usePrevReqIds && prevReqIds.length > 0 ? [true, false] : [false];
      for (const tryReqIds of attempts) {
        const payload = {
          text,
          model_id: voice.model,
          voice_settings: voice.settings,
        };
        if (tryReqIds && prevReqIds.length > 0) {
          payload.previous_request_ids = prevReqIds.slice(-3);
        } else if (prevText) {
          payload.previous_text = prevText;
        }
        if (nextText) {
          payload.next_text = nextText;
        }

        const resp = await fetch(url, {
          method: 'POST',
          headers: {
            'xi-api-key': apiKey,
            'Content-Type': 'application/json',
            Accept: 'application/json',
          },
          body: JSON.stringify(payload),
          signal: AbortSignal.timeout(120_000),
        });

        if (resp.ok) {
          const reqId = resp.headers.get('request-id') ?? '';
          const data = await resp.json();
          if (!selectedFormat) {
            selectedFormat = fmt;
            console.log(`  [audio format locked -> ${fmt}]`);
          }
          const rawBuffer = Buffer.from(data.audio_base64, 'base64');
          const alignment = data.alignment ?? data.normalized_alignment;
          if (!alignment?.characters?.length) {
            throw new Error('ElevenLabs response missing character alignment.');
          }
          return { rawBuffer, alignment, reqId, fmt };
        }

        const body = (await resp.text()).slice(0, 400);
        lastErr = `ElevenLabs HTTP ${resp.status} (${fmt}): ${body}`;
        const low = body.toLowerCase();
        if (
          (resp.status === 400 || resp.status === 403 || resp.status === 422) &&
          (low.includes('output_format') || low.includes('format') || low.includes('tier') || low.includes('subscription'))
        ) {
          console.log(`  [format ${fmt} unavailable on tier, trying next...]`);
          break;
        }
        if (
          tryReqIds &&
          (resp.status === 400 || resp.status === 422) &&
          (low.includes('previous_request_ids') || low.includes('request_id') || low.includes('not supported'))
        ) {
          usePrevReqIds = false;
          console.log('  [previous_request_ids unsupported on model; using previous_text/next_text]');
          continue;
        }
        throw new Error(lastErr);
      }
    }
    throw new Error(lastErr ?? 'All ElevenLabs output formats failed');
  }

  return { callScene };
}

async function synthSceneRhythmGated({ client, voice, cacheDir, noCache, label, text, prevReqIds, prevText, nextText }) {
  const hash = cacheKeyForScene(voice, text);
  const safeLabel = label.replace(/\//g, '_');
  const rawPath = join(cacheDir, `${safeLabel}_${hash}.bin`);
  const metaPath = join(cacheDir, `${safeLabel}_${hash}.meta.json`);

  if (!noCache && existsSync(rawPath) && existsSync(metaPath)) {
    const info = await stat(rawPath);
    if (info.size > 4000) {
      const meta = JSON.parse(await readFile(metaPath, 'utf8'));
      console.log(
        `    [${label}] cached clean take (max_gap=${Number(meta.maxGap ?? 0).toFixed(2)}s, ${meta.fmt ?? 'mp3'})`,
      );
      return {
        rawBuffer: await readFile(rawPath),
        alignment: meta.alignment,
        reqId: meta.requestId ?? '',
        fmt: meta.fmt ?? 'mp3_44100_128',
      };
    }
  }

  let best = null;
  const maxAttempts = voice.maxAttempts ?? 2;
  for (let attempt = 1; attempt <= maxAttempts; attempt += 1) {
    let take;
    try {
      take = await client.callScene(text, prevReqIds, prevText, nextText);
    } catch (err) {
      if (best && String(err).includes('quota_exceeded')) {
        console.log(`    [${label}] quota hit on re-roll ${attempt}; keeping best take (max_gap=${best.maxGap.toFixed(2)}s)`);
        break;
      }
      throw err;
    }
    const bad = inspectMidClausePauses(take.alignment, voice.maxMidClauseGapSec);
    const maxGap = bad.reduce((m, item) => Math.max(m, item.gap), 0);
    const score = bad.length * 10 + maxGap;
    if (!best || score < best.score) {
      best = { score, ...take, maxGap };
    }
    if (bad.length === 0) {
      console.log(`    [${label}] take ${attempt} PASS (0 mid-clause gaps > ${voice.maxMidClauseGapSec.toFixed(2)}s, ${take.fmt})`);
      break;
    }
    const desc = bad.map((b) => `"${b.prev}"->${b.gap.toFixed(2)}s->"${b.next}"`).join(', ');
    if (attempt < maxAttempts) {
      console.log(`    [${label}] take ${attempt} REJECTED for rhythm glitch (${desc}) -> re-rolling...`);
    } else {
      console.log(`    [${label}] kept cleanest of ${maxAttempts} takes (max_gap=${best.maxGap.toFixed(2)}s)`);
    }
  }

  await writeFile(rawPath, best.rawBuffer);
  await writeFile(
    metaPath,
    JSON.stringify({ alignment: best.alignment, requestId: best.reqId, maxGap: best.maxGap, fmt: best.fmt }),
  );
  return { rawBuffer: best.rawBuffer, alignment: best.alignment, reqId: best.reqId, fmt: best.fmt };
}

async function buildFilm({ film, voice, client, cacheDir, noCache, syncTs }) {
  console.log(`\n=== Building ${film.id} (${film.title}) — ${voice.label} (${voice.model}) + studio mastering ===`);
  const spokenScenes = film.scenes.filter((sc) => sc.lines.length > 0);
  const reqIds = [];
  const rawClips = new Map();

  for (let idx = 0; idx < spokenScenes.length; idx += 1) {
    const sc = spokenScenes[idx];
    const scText = sc.lines.join(' ');
    const prevText = idx > 0 ? spokenScenes[idx - 1].lines.join(' ') : null;
    const nextText = idx + 1 < spokenScenes.length ? spokenScenes[idx + 1].lines.join(' ') : null;
    const { rawBuffer, alignment, reqId, fmt } = await synthSceneRhythmGated({
      client,
      voice,
      cacheDir,
      noCache,
      label: `${film.id}/${sc.id}`,
      text: scText,
      prevReqIds: reqIds,
      prevText,
      nextText,
    });
    if (reqId) reqIds.push(reqId);

    const wav48 = await decodeAndMasterMono(rawBuffer, fmt);
    const alnStr = alignment.characters.join('');
    const lineSpans = alignLineSpans(alnStr, sc.lines);
    rawClips.set(sc.id, { wav48, alignment, lineSpans });
  }

  // Compute one shared film-wide RMS gain (-18.8 dBFS over active speech samples > -36 dBFS).
  const activeThresh = 10 ** (-36 / 20);
  let activeSumSq = 0;
  let activeCount = 0;
  for (const { wav48 } of rawClips.values()) {
    for (let i = 0; i < wav48.length; i += 1) {
      const s = wav48[i];
      if (Math.abs(s) > activeThresh) {
        activeSumSq += s * s;
        activeCount += 1;
      }
    }
  }
  const filmRms = activeCount > 0 ? Math.sqrt(activeSumSq / activeCount) : 0.1;
  const filmGain = 10 ** (-18.8 / 20) / Math.max(filmRms, 1e-6);

  const clips = [];
  const scenesMeta = [];
  const subtitles = [];
  let subIdx = 1;
  let cursor = 0;

  for (let si = 0; si < film.scenes.length; si += 1) {
    const sc = film.scenes[si];
    const scStart = cursor;
    const linesMeta = [];
    let scDur;

    if (sc.lines.length > 0) {
      const { wav48, alignment, lineSpans } = rawClips.get(sc.id);
      const starts = alignment.character_start_times_seconds;
      const ends = alignment.character_end_times_seconds;
      const alnStr = alignment.characters.join('');

      const tFirst = Number(starts[lineSpans[0].startIdx]);
      const tLast = Number(ends[lineSpans[lineSpans.length - 1].endIdx - 1]);
      const i0 = Math.max(0, Math.round((tFirst - 0.04) * OUT_RATE));
      const i1 = Math.min(wav48.length, Math.round((tLast + 0.12) * OUT_RATE));
      const seg = new Float32Array(Math.max(0, i1 - i0));
      let peak = 0;
      for (let i = 0; i < seg.length; i += 1) {
        const v = wav48[i0 + i] * filmGain;
        seg[i] = v;
        const av = Math.abs(v);
        if (av > peak) peak = av;
      }
      if (peak > 0.88) {
        const scale = 0.88 / peak;
        for (let i = 0; i < seg.length; i += 1) seg[i] *= scale;
      }

      const fadeN = Math.min(Math.floor(seg.length / 4), Math.floor(0.012 * OUT_RATE));
      if (fadeN > 1) {
        for (let i = 0; i < fadeN; i += 1) {
          const ramp = 0.5 * (1 - Math.cos((i / (fadeN - 1)) * Math.PI));
          seg[i] *= ramp;
          seg[seg.length - 1 - i] *= ramp;
        }
      }

      const segT0 = i0 / OUT_RATE;
      const leadInSeg = Math.max(0, tFirst - segT0);
      const actualBefore = Math.max(0.05, sc.before - leadInSeg);
      clips.push({ startSec: scStart + actualBefore, seg });

      for (let li = 0; li < lineSpans.length; li += 1) {
        const { startIdx, endIdx, text: displayText } = lineSpans[li];
        const lsRaw = Number(starts[startIdx]);
        const leRaw = Number(ends[endIdx - 1]);
        const localStart = round4(actualBefore + (lsRaw - segT0));
        const localEnd = round4(actualBefore + (leRaw - segT0));
        const absStart = round4(scStart + localStart);
        const absEnd = round4(scStart + localEnd);
        linesMeta.push({
          index: li,
          text: displayText,
          start: absStart,
          end: absEnd,
          localStart,
          localEnd,
          duration: round4(localEnd - localStart),
        });

        const chunks = splitTextForSubtitles(displayText, 86);
        let cpos = startIdx;
        for (const ctext of chunks) {
          const ciStart = alnStr.indexOf(ctext, cpos);
          let cAbsS = absStart;
          let cAbsE = absEnd;
          if (ciStart >= 0 && ciStart < endIdx) {
            cAbsS = round4(scStart + actualBefore + (Number(starts[ciStart]) - segT0));
            cAbsE = round4(scStart + actualBefore + (Number(ends[Math.min(endIdx - 1, ciStart + ctext.length - 1)]) - segT0));
            cpos = ciStart + ctext.length;
          }
          subtitles.push({
            index: subIdx,
            start: cAbsS,
            end: cAbsE,
            text: ctext,
          });
          subIdx += 1;
        }
      }

      const tailInSeg = Math.max(0, segT0 + seg.length / OUT_RATE - tLast);
      const extraAfter = Math.max(0.05, sc.after - tailInSeg);
      scDur = round4(actualBefore + seg.length / OUT_RATE + extraAfter);
      console.log(`  [${sc.id.padEnd(13)}] speech ${(tLast - tFirst).toFixed(2).padStart(5)}s -> scene ${scDur.toFixed(2).padStart(5)}s`);
    } else {
      scDur = round4(Number(sc.silentDuration ?? 4.0));
      console.log(`  [${sc.id.padEnd(13)}] ${scDur.toFixed(2).padStart(5)}s (silent visual hold)`);
    }

    const scEnd = round4(scStart + scDur);
    scenesMeta.push({
      index: si,
      id: sc.id,
      title: sc.title,
      start: round4(scStart),
      end: scEnd,
      duration: scDur,
      lines: linesMeta,
    });
    cursor = scEnd;
  }

  const totalDur = round4(cursor);
  const audioDur = round4(totalDur + 0.45);
  const totalSamples = Math.ceil(audioDur * OUT_RATE);

  const voiceMono = new Float32Array(totalSamples);
  const speechMask = new Float32Array(totalSamples);
  for (const { startSec, seg } of clips) {
    const idx0 = Math.round(startSec * OUT_RATE);
    const idx1 = Math.min(totalSamples, idx0 + seg.length);
    for (let i = idx0; i < idx1; i += 1) {
      voiceMono[i] += seg[i - idx0];
      speechMask[i] = 1.0;
    }
  }

  const speechEnv = boxcarEnvelope(speechMask, Math.floor(0.3 * OUT_RATE));
  const stereo = makeFeltKeysBed(speechEnv, OUT_RATE);
  for (let i = 0; i < totalSamples; i += 1) {
    const v = voiceMono[i];
    stereo[i * 2] += v;
    stereo[i * 2 + 1] += v;
  }

  await mkdir(AUDIO_DIR, { recursive: true });
  const outPath = join(AUDIO_DIR, film.audioFile);
  await encodeStereoM4a(stereo, outPath);
  const realAudioDur = await probeDuration(outPath);

  const wordCount = scenesMeta.reduce(
    (sum, s) => sum + s.lines.reduce((ls, l) => ls + l.text.trim().split(/\s+/).length, 0),
    0,
  );
  const speakSec = scenesMeta.reduce((sum, s) => sum + s.lines.reduce((ls, l) => ls + l.duration, 0), 0);
  const wpm = speakSec > 0 ? Math.round((wordCount / speakSec) * 60) : 0;
  console.log(
    `  => WROTE ${film.audioFile} | total=${totalDur.toFixed(2)}s (${formatDurationLabel(totalDur)}), ` +
      `audio=${realAudioDur.toFixed(2)}s | ${wordCount}w (${wpm} wpm active)`,
  );

  const timeline = {
    title: film.title,
    scenes: scenesMeta,
    totalDuration: totalDur,
    audioDuration: realAudioDur,
  };

  if (syncTs) {
    const tsPath = join(FILMS_SRC_DIR, `${film.id}.ts`);
    const prevSource = await readFile(tsPath, 'utf8');
    const nextSource = patchFilmModuleSource(prevSource, film.id, timeline, subtitles);
    await writeFile(tsPath, nextSource, 'utf8');
    console.log(`  => SYNCED ${tsPath}`);
  }

  return { timeline, subtitles };
}

async function main() {
  const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: {
      'key-file': { type: 'string' },
      scripts: { type: 'string', default: DEFAULT_SCRIPTS_PATH },
      'cache-dir': { type: 'string' },
      'timings-out': { type: 'string' },
      'sync-ts': { type: 'boolean', default: false },
      'no-cache': { type: 'boolean', default: false },
      'dry-run': { type: 'boolean', default: false },
    },
  });

  const manifest = JSON.parse(await readFile(resolve(values.scripts), 'utf8'));
  const validationErrors = validateScriptsManifest(manifest);
  if (validationErrors.length > 0) {
    console.error('Script validation failed:\n  - ' + validationErrors.join('\n  - '));
    process.exit(1);
  }

  const only = new Set(positionals);
  const selectedFilms = manifest.films.filter((f) => only.size === 0 || only.has(f.id));
  if (selectedFilms.length === 0) {
    console.error(`No matching film id(s): ${positionals.join(', ')}. Available: ${manifest.films.map((f) => f.id).join(', ')}`);
    process.exit(1);
  }

  const cacheDir = resolve(
    values['cache-dir'] ?? join(tmpdir(), 'silo-trilogy-audio-cache', `simone_v4_${manifest.voice.id}`),
  );
  await mkdir(cacheDir, { recursive: true });

  if (values['dry-run']) {
    console.log(`Dry run OK (${manifest.voice.label} · ${manifest.voice.model} · cache: ${cacheDir})`);
    for (const film of selectedFilms) {
      let cached = 0;
      const spoken = film.scenes.filter((s) => s.lines.length > 0);
      for (const sc of spoken) {
        const hash = cacheKeyForScene(manifest.voice, sc.lines.join(' '));
        const safeLabel = `${film.id}_${sc.id}`;
        if (existsSync(join(cacheDir, `${safeLabel}_${hash}.bin`))) cached += 1;
      }
      const words = spoken.reduce((acc, s) => acc + s.lines.join(' ').trim().split(/\s+/).length, 0);
      console.log(`  - ${film.id}: ${spoken.length} spoken scenes (${cached} cached, ${spoken.length - cached} to synthesize), ${words} words`);
    }
    return;
  }

  let apiKey = process.env.ELEVENLABS_API_KEY?.trim() ?? '';
  if (values['key-file']) {
    apiKey = (await readFile(resolve(values['key-file']), 'utf8')).trim();
  }
  if (!apiKey) {
    console.error('Missing ElevenLabs API key. Pass --key-file <path> or set ELEVENLABS_API_KEY.');
    process.exit(1);
  }

  const client = createElevenLabsClient(apiKey, manifest.voice);
  const timingsOutPath = values['timings-out'] ? resolve(values['timings-out']) : null;
  const existing = timingsOutPath && existsSync(timingsOutPath) ? JSON.parse(await readFile(timingsOutPath, 'utf8')) : {};

  for (const film of selectedFilms) {
    existing[film.id] = await buildFilm({
      film,
      voice: manifest.voice,
      client,
      cacheDir,
      noCache: values['no-cache'],
      syncTs: values['sync-ts'],
    });
  }

  if (timingsOutPath) {
    await writeFile(timingsOutPath, JSON.stringify(existing, null, 2) + '\n', 'utf8');
    console.log(`\nWrote timing manifest -> ${timingsOutPath}`);
  }
}

if (resolve(process.argv[1] ?? '') === fileURLToPath(import.meta.url)) {
  main().catch((err) => {
    console.error(err instanceof Error ? err.message : String(err));
    process.exit(1);
  });
}
