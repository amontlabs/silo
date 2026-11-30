import './trilogy.css';
import { TrilogyEngine } from './engine';
import { FILM_MODULES } from './registry';
import type { FilmId, ThemeMode } from './types';

declare global {
  interface Window {
    __exportReady?: boolean;
    __exportDuration?: number;
    renderAt?: (t: number) => void;
  }
}

const params = new URLSearchParams(window.location.search);
const filmParam = params.get('film');
const filmId: FilmId = filmParam === 'overview' || filmParam === 'architecture' ? filmParam : 'teaser';
const theme: ThemeMode = params.get('theme') === 'light' ? 'light' : 'dark';
const showSubs = params.get('nosubs') !== '1';

document.documentElement.dataset.theme = theme;

const host = document.getElementById('export-host')!;
const engine = new TrilogyEngine(host, { exportMode: true, showExportSubs: showSubs });
const mod = FILM_MODULES[filmId];
engine.load(mod, 0);

window.renderAt = (t: number) => engine.renderAt(t);
window.__exportDuration = Math.max(mod.timeline.totalDuration, mod.timeline.audioDuration);
window.__exportReady = true;
